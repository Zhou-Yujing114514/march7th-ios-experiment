//
//  CPythonBridge.c
//  March7thiOS
//
//  See CPythonBridge.h for the contract. The short version: this file owns the
//  interpreter, owns the GIL, and owns one Python object that the official core
//  talks to. Everything it does on behalf of Swift goes through the callback
//  vtable, so no Objective-C or Swift types leak in here.
//

#define PY_SSIZE_T_CLEAN
#include <Python.h>

#include <stdlib.h>
#include <string.h>

#include "CPythonBridge.h"

// MARK: - Helpers

static char *m7a_strdup(const char *value) {
    if (value == NULL) {
        return NULL;
    }
    size_t length = strlen(value) + 1;
    char *copy = (char *)malloc(length);
    if (copy != NULL) {
        memcpy(copy, value, length);
    }
    return copy;
}

/// Turns the pending Python exception into a single UTF-8 string that keeps the
/// traceback. Losing the traceback here would make every failure look like a
/// bare message with no line number, which is exactly what makes embedded
/// interpreter bugs expensive to chase.
static char *m7a_take_error(void) {
    PyObject *type = NULL;
    PyObject *value = NULL;
    PyObject *traceback = NULL;
    PyErr_Fetch(&type, &value, &traceback);
    if (type == NULL && value == NULL) {
        return m7a_strdup("unknown Python error");
    }
    PyErr_NormalizeException(&type, &value, &traceback);

    char *message = NULL;
    PyObject *formatter = PyImport_ImportModule("traceback");
    if (formatter != NULL && value != NULL) {
        PyObject *lines = PyObject_CallMethod(formatter, "format_exception", "OOO",
                                              type ? type : Py_None,
                                              value,
                                              traceback ? traceback : Py_None);
        if (lines != NULL) {
            PyObject *separator = PyUnicode_FromString("");
            PyObject *joined = separator ? PyUnicode_Join(separator, lines) : NULL;
            if (joined != NULL) {
                const char *utf8 = PyUnicode_AsUTF8(joined);
                if (utf8 != NULL) {
                    message = m7a_strdup(utf8);
                }
                Py_DECREF(joined);
            }
            Py_XDECREF(separator);
            Py_DECREF(lines);
        }
        Py_DECREF(formatter);
    }

    if (message == NULL) {
        PyErr_Clear();
        if (value != NULL) {
            PyObject *text = PyObject_Str(value);
            if (text != NULL) {
                const char *utf8 = PyUnicode_AsUTF8(text);
                if (utf8 != NULL) {
                    message = m7a_strdup(utf8);
                }
                Py_DECREF(text);
            }
        }
    }

    Py_XDECREF(type);
    Py_XDECREF(value);
    Py_XDECREF(traceback);
    return message != NULL ? message : m7a_strdup("unknown Python error");
}

static void m7a_set_error(char **errorOut, const char *message) {
    if (errorOut != NULL) {
        *errorOut = m7a_strdup(message);
    }
}

// MARK: - Python stdout/stderr capture

static M7ALogFn g_logFn = NULL;
static void *g_logContext = NULL;

void M7ASetLogCallback(M7ALogFn fn, void *context) {
    g_logFn = fn;
    g_logContext = context;
}

static PyObject *m7a_log_log(PyObject *self, PyObject *args) {
    int level = 0;
    const char *message = NULL;
    if (!PyArg_ParseTuple(args, "is", &level, &message)) {
        return NULL;
    }
    if (g_logFn != NULL && message != NULL) {
        g_logFn(g_logContext, level, message);
    }
    Py_RETURN_NONE;
}

static PyMethodDef m7a_log_methods[] = {
    {"log", m7a_log_log, METH_VARARGS,
     "Forward one line of Python output to the Swift log area."},
    {NULL, NULL, 0, NULL},
};

static struct PyModuleDef m7a_log_module = {
    PyModuleDef_HEAD_INIT,
    "m7a_log",
    "Native log sink for embedded Python stdout/stderr.",
    -1,
    m7a_log_methods,
};

/// Replaces sys.stdout/sys.stderr with line-buffered writers that call back into
/// Swift. The official core prints progress and warnings through these streams;
/// without this they are lost in the embedded process.
static int m7a_install_stdio(void) {
    PyObject *module = PyModule_Create(&m7a_log_module);
    if (module == NULL) {
        return -1;
    }
    PyObject *sys = PyImport_ImportModule("sys");
    if (sys == NULL) {
        Py_DECREF(module);
        return -1;
    }
    PyObject *modules = PyModule_GetDict(sys);
    if (modules == NULL || PyDict_SetItemString(modules, "m7a_log", module) != 0) {
        Py_DECREF(sys);
        Py_DECREF(module);
        return -1;
    }
    Py_DECREF(sys);
    // PyDict_SetItemString keeps its own reference, so the local one is free.
    Py_DECREF(module);

    static const char *install_code =
        "import sys, m7a_log\n"
        "class _M7ALogWriter:\n"
        "    def __init__(self, level):\n"
        "        self.level = level\n"
        "        self.buffer = ''\n"
        "    def write(self, text):\n"
        "        if not text:\n"
        "            return 0\n"
        "        self.buffer += text\n"
        "        while '\\n' in self.buffer:\n"
        "            line, self.buffer = self.buffer.split('\\n', 1)\n"
        "            if line:\n"
        "                m7a_log.log(self.level, line)\n"
        "        return len(text)\n"
        "    def flush(self):\n"
        "        if self.buffer:\n"
        "            m7a_log.log(self.level, self.buffer)\n"
        "            self.buffer = ''\n"
        "    def isatty(self):\n"
        "        return False\n"
        "sys.stdout = _M7ALogWriter(0)\n"
        "sys.stderr = _M7ALogWriter(2)\n";
    if (PyRun_SimpleString(install_code) != 0) {
        PyErr_Print();
        return -1;
    }
    return 0;
}

static void m7a_flush_stdio_locked(void) {
    if (!Py_IsInitialized()) {
        return;
    }
    PyRun_SimpleString("import sys\n"
                       "try:\n"
                       "    sys.stdout.flush()\n"
                       "    sys.stderr.flush()\n"
                       "except Exception:\n"
                       "    pass\n");
    PyErr_Clear();
}

// MARK: - The object the official core calls

typedef struct {
    PyObject_HEAD
    M7AHostCallbacks callbacks;
} M7ANative;

static PyObject *m7a_native_call_host(M7ANative *self, PyObject *args) {
    const char *method = NULL;
    const char *arguments = NULL;
    if (!PyArg_ParseTuple(args, "ss", &method, &arguments)) {
        return NULL;
    }
    if (self->callbacks.callHost == NULL) {
        Py_RETURN_NONE;
    }
    char *result = self->callbacks.callHost(self->callbacks.context, method, arguments);
    if (result == NULL) {
        Py_RETURN_NONE;
    }
    PyObject *value = PyUnicode_FromString(result);
    M7AFreeString(result);
    return value;
}

static PyObject *m7a_native_capture_host(M7ANative *self, PyObject *args) {
    const char *arguments = NULL;
    if (!PyArg_ParseTuple(args, "s", &arguments)) {
        return NULL;
    }
    if (self->callbacks.captureHost == NULL) {
        Py_RETURN_NONE;
    }
    const void *data = NULL;
    size_t length = 0;
    char *metadata = self->callbacks.captureHost(self->callbacks.context, arguments, &data, &length);
    if (metadata == NULL) {
        Py_RETURN_NONE;
    }
    PyObject *meta = PyUnicode_FromString(metadata);
    M7AFreeString(metadata);
    if (meta == NULL) {
        return NULL;
    }

    PyObject *blob = NULL;
    if (data != NULL && length > 0) {
        blob = PyBytes_FromStringAndSize((const char *)data, (Py_ssize_t)length);
    } else {
        blob = Py_None;
        Py_INCREF(blob);
    }
    if (blob == NULL) {
        Py_DECREF(meta);
        return NULL;
    }
    PyObject *pair = PyTuple_Pack(2, meta, blob);
    Py_DECREF(meta);
    Py_DECREF(blob);
    return pair;
}

static PyObject *m7a_native_emit(M7ANative *self, PyObject *args) {
    const char *event = NULL;
    const char *payload = NULL;
    if (!PyArg_ParseTuple(args, "ss", &event, &payload)) {
        return NULL;
    }
    if (self->callbacks.emit != NULL) {
        self->callbacks.emit(self->callbacks.context, event, payload);
    }
    Py_RETURN_NONE;
}

static PyMethodDef m7a_native_methods[] = {
    {"call_host", (PyCFunction)m7a_native_call_host, METH_VARARGS,
     "Forward one host call to the native WebKit adapter."},
    {"capture_host", (PyCFunction)m7a_native_capture_host, METH_VARARGS,
     "Forward one capture to the native WebKit adapter; returns (metadata, data)."},
    {"emit", (PyCFunction)m7a_native_emit, METH_VARARGS,
     "Forward one runtime event to Swift."},
    {NULL, NULL, 0, NULL},
};

static PyTypeObject M7ANativeType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "m7a_native.Native",
    .tp_basicsize = sizeof(M7ANative),
    .tp_itemsize = 0,
    .tp_flags = Py_TPFLAGS_DEFAULT,
    .tp_doc = "Bridge object handed to ios_task.run as both bridge and host.",
    .tp_methods = m7a_native_methods,
    .tp_new = PyType_GenericNew,
};

static PyObject *m7a_native_new(const M7AHostCallbacks *callbacks) {
    M7ANative *native = PyObject_New(M7ANative, &M7ANativeType);
    if (native == NULL) {
        return NULL;
    }
    native->callbacks = *callbacks;
    return (PyObject *)native;
}

// MARK: - Interpreter lifecycle

/// The interpreter is started on the main thread and then released so that
/// worker threads can take the GIL. Without this the first PyGILState_Ensure
/// from the task queue would deadlock against the main thread.
static PyThreadState *g_mainThreadState = NULL;

/// The bridge object created for the running task. Stop/pause/resume reach the
/// official threading.Event through it, which is why it outlives the call.
static PyObject *g_runningBridge = NULL;

static PyObject *m7a_import_ios_task(void) {
    // ``ios_task`` lives beside the other Swift-facing shims on sys.path; the
    // build phase appends that directory before the first run.
    return PyImport_ImportModule("ios_task");
}

int M7APythonStart(const char *homePath, char **errorOut) {
    if (errorOut != NULL) {
        *errorOut = NULL;
    }
    if (Py_IsInitialized()) {
        return 0;
    }

    PyStatus status;
    PyConfig config;
    PyConfig_InitPythonConfig(&config);
    // The official core installs no signal handlers and owns no argv; keeping
    // both off avoids fighting the UIKit run loop.
    config.install_signal_handlers = 0;
    config.parse_argv = 0;
    config.write_bytecode = 0;
    // Environment variables stay enabled so PYTHONPATH set by the build phase
    // still reaches the interpreter.
    config.use_environment = 1;

    status = PyConfig_SetBytesString(&config, &config.home, homePath);
    if (PyStatus_Exception(status)) {
        PyConfig_Clear(&config);
        m7a_set_error(errorOut, status.err_msg != NULL ? status.err_msg : "PyConfig home rejected");
        return -1;
    }
    status = PyConfig_SetBytesString(&config, &config.program_name, "March7thiOS");
    if (PyStatus_Exception(status)) {
        PyConfig_Clear(&config);
        m7a_set_error(errorOut, status.err_msg != NULL ? status.err_msg : "PyConfig program_name rejected");
        return -1;
    }

    status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) {
        m7a_set_error(errorOut, status.err_msg != NULL ? status.err_msg : "Py_InitializeFromConfig failed");
        return -1;
    }

    if (m7a_install_stdio() != 0) {
        m7a_set_error(errorOut, "无法安装 Python stdout/stderr 日志捕获");
        return -1;
    }

    if (PyType_Ready(&M7ANativeType) < 0) {
        PyErr_Clear();
        m7a_set_error(errorOut, "PyType_Ready failed for the native bridge type");
        return -1;
    }

    g_mainThreadState = PyEval_SaveThread();
    return 0;
}

int M7APythonAddSearchPath(const char *path, char **errorOut) {
    if (errorOut != NULL) {
        *errorOut = NULL;
    }
    if (!Py_IsInitialized()) {
        m7a_set_error(errorOut, "CPython 尚未初始化");
        return -1;
    }
    PyGILState_STATE gil = PyGILState_Ensure();
    int result = -1;
    PyObject *sysPath = PySys_GetObject("path");
    if (sysPath != NULL) {
        PyObject *entry = PyUnicode_FromString(path);
        if (entry != NULL) {
            // Append rather than insert: the standard library must win over a
            // bundled copy of the same module name.
            if (PyList_Append(sysPath, entry) == 0) {
                result = 0;
            }
            Py_DECREF(entry);
        }
    }
    if (result != 0) {
        if (errorOut != NULL) {
            *errorOut = m7a_take_error();
        }
    }
    PyGILState_Release(gil);
    return result;
}

int M7APythonRun(M7AHostCallbacks callbacks,
                 const char *coreRoot,
                 const char *workspace,
                 const char *runID,
                 const char *task,
                 const char *settingsJSON,
                 const char *language,
                 char **codeOut,
                 char **errorOut) {
    if (codeOut != NULL) {
        *codeOut = NULL;
    }
    if (errorOut != NULL) {
        *errorOut = NULL;
    }
    if (!Py_IsInitialized()) {
        m7a_set_error(errorOut, "CPython 尚未初始化");
        return -1;
    }

    PyGILState_STATE gil = PyGILState_Ensure();
    int result = -1;
    PyObject *module = NULL;
    PyObject *native = NULL;
    PyObject *settings = NULL;
    PyObject *outcome = NULL;

    module = m7a_import_ios_task();
    if (module == NULL) {
        goto done;
    }

    native = m7a_native_new(&callbacks);
    if (native == NULL) {
        goto done;
    }

    // The settings payload is always a JSON object produced by the Swift side.
    PyObject *json = PyImport_ImportModule("json");
    if (json == NULL) {
        goto done;
    }
    settings = PyObject_CallMethod(json, "loads", "s", settingsJSON);
    Py_DECREF(json);
    if (settings == NULL) {
        goto done;
    }
    if (!PyDict_Check(settings)) {
        PyErr_SetString(PyExc_TypeError, "settings must decode to a JSON object");
        goto done;
    }

    // The official entry point takes the bridge and the host as two objects; the
    // same instance serves both because it exposes all three callbacks.
    outcome = PyObject_CallMethod(module, "run", "ssssOsOO",
                                  coreRoot, workspace, runID, task,
                                  settings, language, native, native);
    if (outcome == NULL) {
        goto done;
    }

    const char *code = PyUnicode_AsUTF8(outcome);
    if (code == NULL) {
        PyErr_SetString(PyExc_TypeError, "ios_task.run did not return a string code");
        goto done;
    }
    if (codeOut != NULL) {
        *codeOut = m7a_strdup(code);
    }

    Py_XDECREF(g_runningBridge);
    Py_INCREF(native);
    g_runningBridge = native;

    result = 0;

done:
    // Flush partial stdout/stderr lines before releasing the GIL so the last
    // progress line of a task is not lost when the worker thread exits.
    m7a_flush_stdio_locked();
    if (result != 0 && errorOut != NULL) {
        *errorOut = m7a_take_error();
    }
    Py_XDECREF(outcome);
    Py_XDECREF(settings);
    Py_XDECREF(native);
    Py_XDECREF(module);
    PyGILState_Release(gil);
    return result;
}

// MARK: - Cooperative control

static void m7a_call_bridge(const char *method) {
    if (!Py_IsInitialized() || g_runningBridge == NULL) {
        return;
    }
    PyGILState_STATE gil = PyGILState_Ensure();
    PyObject *result = PyObject_CallMethod(g_runningBridge, method, NULL);
    if (result == NULL) {
        PyErr_Clear();
    } else {
        Py_DECREF(result);
    }
    PyGILState_Release(gil);
}

void M7APythonRequestStop(void) {
    m7a_call_bridge("request_stop");
}

void M7APythonRequestPause(void) {
    m7a_call_bridge("request_pause");
}

void M7APythonRequestResume(void) {
    m7a_call_bridge("request_resume");
}

void M7APythonShutdown(void) {
    if (!Py_IsInitialized()) {
        return;
    }
    PyGILState_Ensure();
    Py_CLEAR(g_runningBridge);
    // Py_FinalizeEx consumes the thread state; do not release the GIL after it.
    Py_FinalizeEx();
    g_mainThreadState = NULL;
}

void M7AFreeString(char *value) {
    free(value);
}
