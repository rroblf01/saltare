#define PY_SSIZE_T_CLEAN
// v1.14: Python 3.15 free-threaded headers declare
//   _Py_ALIGNED_DEF(_PyObject_MIN_ALIGNMENT, uintptr_t) ob_tid;
// with _PyObject_MIN_ALIGNMENT == 4. `zig translate-c` translates the
// _Alignas(4) literally and then rejects it because uintptr_t requires 8.
// Dropping the macro's alignment still leaves uintptr_t's natural alignment
// (8), which is what the C compiler ends up using on 64-bit targets. We only
// consume PyObject as an opaque pointer, so the struct layout is irrelevant.
#define _Py_ALIGNED_DEF(N, T) T
#include <Python.h>
