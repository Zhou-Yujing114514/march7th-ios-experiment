//
//  CPythonBridge.h
//  March7thiOS
//
//  C boundary between the embedded CPython 3.14 runtime and Swift.
//
//  Swift cannot build a PyTypeObject or drive the GIL, and the official core
//  expects plain Python objects it can call back into. This layer owns both:
//  it creates one Python object exposing ``emit``, ``call_host`` and
//  ``capture_host``, and forwards those calls to Swift through a vtable so the
//  C code never needs to know about ARC.
//
//  All strings crossing the boundary are UTF-8. Anything returned through an
//  out-parameter is heap allocated and must be released with M7AFreeString.
//

#ifndef CPYTHON_BRIDGE_H
#define CPYTHON_BRIDGE_H

#include <stddef.h>

/// Handles one call from Python's IOSWebHost into the native 13-method host.
/// Returns a heap-allocated JSON string, or NULL to answer ``None``.
typedef char *(*M7AHostCallFn)(void *context,
                               const char *method,
                               const char *argumentsJSON);

/// Handles one capture. ``metadataOut`` is a heap-allocated JSON string and
/// ``dataOut`` points at a buffer that stays valid until the next capture on
/// the same context. Both may be NULL/zero for a failed capture.
typedef char *(*M7AHostCaptureFn)(void *context,
                                  const char *argumentsJSON,
                                  const void **dataOut,
                                  size_t *lengthOut);

/// Handles one event from Python's IOSBridge. ``payloadJSON`` is never NULL.
typedef void (*M7AEmitFn)(void *context,
                          const char *event,
                          const char *payloadJSON);

/// Handles one line of Python stdout/stderr. ``level`` is 0 for stdout,
/// 1 for warnings and 2 for stderr/errors. The string is NUL-terminated and
/// remains valid only for the duration of the callback.
typedef void (*M7ALogFn)(void *context,
                         int level,
                         const char *message);

typedef struct {
    void *context;
    M7AHostCallFn callHost;
    M7AHostCaptureFn captureHost;
    M7AEmitFn emit;
} M7AHostCallbacks;

/// Installs the global Python log sink. Call once before M7APythonStart; the
/// callback may be invoked from a Python worker thread.
void M7ASetLogCallback(M7ALogFn fn, void *context);

/// Initialises CPython once. ``homePath`` is the directory that contains
/// ``lib/python3.14``, normally the embedded Python.framework.
/// Returns 0 on success; on failure returns -1 and fills ``errorOut``.
int M7APythonStart(const char *homePath, char **errorOut);

/// Appends a directory to ``sys.path`` so wheel contents unpacked beside the
/// framework are importable. Call after M7APythonStart and before the first run.
int M7APythonAddSearchPath(const char *path, char **errorOut);

/// Imports ``ios_task`` and runs one task on the calling thread.
/// ``settingsJSON`` must decode to a JSON object.
/// Returns 0 and fills ``codeOut`` with the official result code
/// ("success", "stopped", "task_failed", ...); returns -1 and fills
/// ``errorOut`` with the Python traceback on failure.
int M7APythonRun(M7AHostCallbacks callbacks,
                 const char *coreRoot,
                 const char *workspace,
                 const char *runID,
                 const char *task,
                 const char *settingsJSON,
                 const char *language,
                 char **codeOut,
                 char **errorOut);

/// Cooperative control. Safe to call from any thread; they never block on the
/// task loop because the official bridge only flips a threading.Event.
void M7APythonRequestStop(void);
void M7APythonRequestPause(void);
void M7APythonRequestResume(void);

/// Releases the runtime. The interpreter cannot be restarted afterwards.
void M7APythonShutdown(void);

/// Frees a string produced by this bridge.
void M7AFreeString(char *value);

#endif /* CPYTHON_BRIDGE_H */
