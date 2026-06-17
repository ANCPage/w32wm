/* w32wm-core.c -- Emacs dynamic module for Win32 window management.
 *
 * This module exposes Win32 API functions to Emacs Lisp, enabling
 * EXWM-style window embedding on Windows. It wraps SetParent,
 * MoveWindow, FindWindow, and related APIs.
 *
 * Compile (MinGW-w64):
 *   gcc -shared -O2 -Wall -o w32wm-core.dll w32wm-core.c \
 *       -I"C:/Program Files/Emacs/emacs-30.1/include" \
 *       -luser32 -lkernel32
 *
 * Load in Emacs:
 *   (module-load (expand-file-name "w32wm-core.dll" user-emacs-directory))
 */

#include <emacs-module.h>
#include <windows.h>
#include <string.h>
#include <stdio.h>

/* Required: declare GPL compatibility */
int plugin_is_GPL_compatible;

/* ---------- Helper: signal an Emacs error ---------- */
static void
signal_error(emacs_env *env, const char *msg)
{
    emacs_value symbol = env->intern(env, "error");
    emacs_value data = env->make_string(env, msg, (ptrdiff_t)strlen(msg));
    env->non_local_exit_signal(env, symbol, data);
}

/* Helper: extract a string from an emacs_value. Caller must free(). */
static char *
extract_string(emacs_env *env, emacs_value val)
{
    ptrdiff_t len = 0;
    env->copy_string_contents(env, val, NULL, &len);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return NULL;
    char *buf = (char *)malloc((size_t)len);
    if (!buf) {
        signal_error(env, "w32wm: memory allocation failed");
        return NULL;
    }
    env->copy_string_contents(env, val, buf, &len);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
        free(buf);
        return NULL;
    }
    return buf;
}

/* ---------- Win32 wrappers exposed to Elisp ---------- */

/* (w32wm--find-window CLASS TITLE)
 * Find a window by class name and/or title. Either can be nil.
 * Returns HWND as integer, or 0 if not found. */
static emacs_value
Fw32wm_find_window(emacs_env *env, ptrdiff_t nargs,
                   emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    char *cls = NULL;
    char *title = NULL;

    if (env->is_not_nil(env, args[0]))
        cls = extract_string(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
        free(cls);
        return env->make_integer(env, 0);
    }

    if (env->is_not_nil(env, args[1]))
        title = extract_string(env, args[1]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
        free(cls);
        free(title);
        return env->make_integer(env, 0);
    }

    HWND hwnd = FindWindowA(cls, title);
    free(cls);
    free(title);

    return env->make_integer(env, (intmax_t)(intptr_t)hwnd);
}

/* Callback state for EnumWindows in find-window-by-pid */
typedef struct {
    DWORD target_pid;
    HWND  result;
} find_pid_state;

static BOOL CALLBACK
enum_windows_pid_cb(HWND hwnd, LPARAM lParam)
{
    find_pid_state *state = (find_pid_state *)lParam;
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid == state->target_pid && IsWindowVisible(hwnd)) {
        /* Pick the first visible top-level window */
        HWND owner = GetWindow(hwnd, GW_OWNER);
        if (owner == NULL) {
            state->result = hwnd;
            return FALSE; /* stop enumerating */
        }
    }
    return TRUE;
}

/* (w32wm--find-window-by-pid PID)
 * Find the main visible window of a process by PID.
 * Returns HWND as integer, or 0 if not found. */
static emacs_value
Fw32wm_find_window_by_pid(emacs_env *env, ptrdiff_t nargs,
                          emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t pid = env->extract_integer(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->make_integer(env, 0);

    find_pid_state state;
    state.target_pid = (DWORD)pid;
    state.result = NULL;

    EnumWindows(enum_windows_pid_cb, (LPARAM)&state);

    return env->make_integer(env, (intmax_t)(intptr_t)state.result);
}

/* Callback state for EnumWindows in get-top-windows */
typedef struct {
    emacs_env *env;
    emacs_value list;
    emacs_value cons_sym;
} get_top_windows_state;

static BOOL CALLBACK
enum_windows_top_cb(HWND hwnd, LPARAM lParam)
{
    get_top_windows_state *state = (get_top_windows_state *)lParam;
    /* Only include visible top-level windows that have no owner */
    if (IsWindowVisible(hwnd)) {
        HWND owner = GetWindow(hwnd, GW_OWNER);
        if (owner == NULL) {
            emacs_value hwnd_val = state->env->make_integer(state->env, (intmax_t)(intptr_t)hwnd);
            emacs_value args[] = { hwnd_val, state->list };
            state->list = state->env->funcall(state->env, state->cons_sym, 2, args);
        }
    }
    return TRUE;
}

/* (w32wm--get-top-windows)
 * Returns a list of all visible top-level HWNDs. */
static emacs_value
Fw32wm_get_top_windows(emacs_env *env, ptrdiff_t nargs,
                       emacs_value args[], void *data)
{
    (void)nargs; (void)args; (void)data;

    get_top_windows_state state;
    state.env = env;
    state.list = env->intern(env, "nil");
    state.cons_sym = env->intern(env, "cons");

    EnumWindows(enum_windows_top_cb, (LPARAM)&state);

    return state.list;
}


/* (w32wm--set-parent CHILD-HWND PARENT-HWND)
 * Reparent a window. PARENT-HWND of 0 means desktop (un-parent).
 * Returns previous parent HWND as integer. */
static emacs_value
Fw32wm_set_parent(emacs_env *env, ptrdiff_t nargs,
                  emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t child_i = env->extract_integer(env, args[0]);
    intmax_t parent_i = env->extract_integer(env, args[1]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->make_integer(env, 0);

    HWND child = (HWND)(intptr_t)child_i;
    HWND parent = (HWND)(intptr_t)parent_i;

    if (!IsWindow(child)) {
        signal_error(env, "w32wm: child HWND is not a valid window");
        return env->make_integer(env, 0);
    }

    HWND prev = SetParent(child, parent);
    if (prev == NULL) {
        char msg[128];
        snprintf(msg, sizeof(msg),
                 "w32wm: SetParent failed (error %lu)", GetLastError());
        signal_error(env, msg);
        return env->make_integer(env, 0);
    }

    return env->make_integer(env, (intmax_t)(intptr_t)prev);
}

/* (w32wm--move-window HWND X Y WIDTH HEIGHT)
 * Move and resize a window. Coordinates are relative to parent. */
static emacs_value
Fw32wm_move_window(emacs_env *env, ptrdiff_t nargs,
                   emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    int x = (int)env->extract_integer(env, args[1]);
    int y = (int)env->extract_integer(env, args[2]);
    int w = (int)env->extract_integer(env, args[3]);
    int h = (int)env->extract_integer(env, args[4]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->intern(env, "nil");

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    if (!IsWindow(hwnd)) {
        signal_error(env, "w32wm: HWND is not a valid window");
        return env->intern(env, "nil");
    }

    BOOL ok = MoveWindow(hwnd, x, y, w, h, TRUE);
    return ok ? env->intern(env, "t") : env->intern(env, "nil");
}

/* (w32wm--set-window-style HWND STYLE)
 * Set GWL_STYLE on a window. Returns previous style. */
static emacs_value
Fw32wm_set_window_style(emacs_env *env, ptrdiff_t nargs,
                        emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    intmax_t style = env->extract_integer(env, args[1]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->make_integer(env, 0);

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    if (!IsWindow(hwnd)) {
        signal_error(env, "w32wm: HWND is not a valid window");
        return env->make_integer(env, 0);
    }

    LONG prev = SetWindowLongW(hwnd, GWL_STYLE, (LONG)style);
    return env->make_integer(env, (intmax_t)prev);
}

/* (w32wm--get-window-style HWND)
 * Get GWL_STYLE of a window. */
static emacs_value
Fw32wm_get_window_style(emacs_env *env, ptrdiff_t nargs,
                        emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->make_integer(env, 0);

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    if (!IsWindow(hwnd)) {
        signal_error(env, "w32wm: HWND is not a valid window");
        return env->make_integer(env, 0);
    }

    LONG style = GetWindowLongW(hwnd, GWL_STYLE);
    return env->make_integer(env, (intmax_t)style);
}

/* (w32wm--set-window-ex-style HWND STYLE)
 * Set GWL_EXSTYLE on a window. Returns previous extended style. */
static emacs_value
Fw32wm_set_window_ex_style(emacs_env *env, ptrdiff_t nargs,
                           emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    intmax_t style = env->extract_integer(env, args[1]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->make_integer(env, 0);

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    if (!IsWindow(hwnd)) {
        signal_error(env, "w32wm: HWND is not a valid window");
        return env->make_integer(env, 0);
    }

    LONG prev = SetWindowLongW(hwnd, GWL_EXSTYLE, (LONG)style);
    return env->make_integer(env, (intmax_t)prev);
}

/* (w32wm--get-window-ex-style HWND)
 * Get GWL_EXSTYLE of a window. */
static emacs_value
Fw32wm_get_window_ex_style(emacs_env *env, ptrdiff_t nargs,
                           emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->make_integer(env, 0);

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    if (!IsWindow(hwnd)) {
        signal_error(env, "w32wm: HWND is not a valid window");
        return env->make_integer(env, 0);
    }

    LONG style = GetWindowLongW(hwnd, GWL_EXSTYLE);
    return env->make_integer(env, (intmax_t)style);
}

/* (w32wm--set-focus HWND)
 * Set keyboard focus to a window. */
static emacs_value
Fw32wm_set_focus(emacs_env *env, ptrdiff_t nargs,
                 emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->intern(env, "nil");

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    if (!IsWindow(hwnd)) {
        signal_error(env, "w32wm: HWND is not a valid window");
        return env->intern(env, "nil");
    }

    HWND prev = SetFocus(hwnd);
    return env->make_integer(env, (intmax_t)(intptr_t)prev);
}

/* (w32wm--attach-thread-input TID1 TID2 ATTACH)
 * Attach or detach the input processing of two threads.
 * ATTACH is non-nil to attach, nil to detach. */
static emacs_value
Fw32wm_attach_thread_input(emacs_env *env, ptrdiff_t nargs,
                           emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t tid1 = env->extract_integer(env, args[0]);
    intmax_t tid2 = env->extract_integer(env, args[1]);
    bool attach = env->is_not_nil(env, args[2]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->intern(env, "nil");

    BOOL ok = AttachThreadInput((DWORD)tid1, (DWORD)tid2, attach ? TRUE : FALSE);
    return ok ? env->intern(env, "t") : env->intern(env, "nil");
}

/* (w32wm--get-window-thread HWND)
 * Get the thread ID of the thread that created a window.
 * Returns (THREAD-ID . PROCESS-ID) as a cons cell. */
static emacs_value
Fw32wm_get_window_thread(emacs_env *env, ptrdiff_t nargs,
                         emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->intern(env, "nil");

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    DWORD pid = 0;
    DWORD tid = GetWindowThreadProcessId(hwnd, &pid);

    emacs_value vtid = env->make_integer(env, (intmax_t)tid);
    emacs_value vpid = env->make_integer(env, (intmax_t)pid);
    emacs_value cons_sym = env->intern(env, "cons");
    emacs_value cons_args[] = { vtid, vpid };
    return env->funcall(env, cons_sym, 2, cons_args);
}

/* (w32wm--is-window HWND)
 * Check if an HWND is still valid. */
static emacs_value
Fw32wm_is_window(emacs_env *env, ptrdiff_t nargs,
                 emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->intern(env, "nil");

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    return IsWindow(hwnd) ? env->intern(env, "t") : env->intern(env, "nil");
}

/* (w32wm--show-window HWND CMD)
 * Show/hide/minimize/maximize a window.
 * CMD: 0=HIDE, 1=NORMAL, 2=MINIMIZED, 3=MAXIMIZED, 5=SHOW, 9=RESTORE */
static emacs_value
Fw32wm_show_window(emacs_env *env, ptrdiff_t nargs,
                   emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    int cmd = (int)env->extract_integer(env, args[1]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->intern(env, "nil");

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    BOOL prev = ShowWindow(hwnd, cmd);
    return prev ? env->intern(env, "t") : env->intern(env, "nil");
}

/* (w32wm--get-window-text HWND)
 * Get the title/text of a window. Returns a string. */
static emacs_value
Fw32wm_get_window_text(emacs_env *env, ptrdiff_t nargs,
                       emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->make_string(env, "", 0);

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    char buf[512];
    int len = GetWindowTextA(hwnd, buf, sizeof(buf));
    if (len <= 0)
        return env->make_string(env, "", 0);

    return env->make_string(env, buf, (ptrdiff_t)len);
}

/* (w32wm--get-window-rect HWND)
 * Get window rectangle. Returns (LEFT TOP RIGHT BOTTOM) as a list. */
static emacs_value
Fw32wm_get_window_rect(emacs_env *env, ptrdiff_t nargs,
                       emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->intern(env, "nil");

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    RECT r;
    if (!GetWindowRect(hwnd, &r))
        return env->intern(env, "nil");

    emacs_value list_sym = env->intern(env, "list");
    emacs_value vals[4] = {
        env->make_integer(env, r.left),
        env->make_integer(env, r.top),
        env->make_integer(env, r.right),
        env->make_integer(env, r.bottom)
    };
    return env->funcall(env, list_sym, 4, vals);
}

/* (w32wm--get-client-rect HWND)
 * Get window client area rectangle. Returns (LEFT TOP RIGHT BOTTOM). */
static emacs_value
Fw32wm_get_client_rect(emacs_env *env, ptrdiff_t nargs,
                       emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->intern(env, "nil");

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    RECT r;
    if (!GetClientRect(hwnd, &r))
        return env->intern(env, "nil");

    emacs_value list_sym = env->intern(env, "list");
    emacs_value vals[4] = {
        env->make_integer(env, r.left),
        env->make_integer(env, r.top),
        env->make_integer(env, r.right),
        env->make_integer(env, r.bottom)
    };
    return env->funcall(env, list_sym, 4, vals);
}

/* (w32wm--get-current-thread-id)
 * Returns the current thread ID (useful for AttachThreadInput). */
static emacs_value
Fw32wm_get_current_thread_id(emacs_env *env, ptrdiff_t nargs,
                             emacs_value args[], void *data)
{
    (void)nargs; (void)args; (void)data;
    return env->make_integer(env, (intmax_t)GetCurrentThreadId());
}

/* (w32wm--set-window-pos HWND X Y W H FLAGS)
 * Fine-grained window positioning with flags.
 * FLAGS: bitmask of SWP_* constants. */
static emacs_value
Fw32wm_set_window_pos(emacs_env *env, ptrdiff_t nargs,
                      emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    int x = (int)env->extract_integer(env, args[1]);
    int y = (int)env->extract_integer(env, args[2]);
    int w = (int)env->extract_integer(env, args[3]);
    int h = (int)env->extract_integer(env, args[4]);
    UINT flags = (UINT)env->extract_integer(env, args[5]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->intern(env, "nil");

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    BOOL ok = SetWindowPos(hwnd, NULL, x, y, w, h, flags);
    return ok ? env->intern(env, "t") : env->intern(env, "nil");
}

/* (w32wm--post-message HWND MSG WPARAM LPARAM)
 * Manually post a window message. Returns t on success. */
static emacs_value
Fw32wm_post_message(emacs_env *env, ptrdiff_t nargs,
                    emacs_value args[], void *data)
{
    (void)nargs; (void)data;

    intmax_t hwnd_i = env->extract_integer(env, args[0]);
    intmax_t msg_i = env->extract_integer(env, args[1]);
    intmax_t wparam_i = env->extract_integer(env, args[2]);
    intmax_t lparam_i = env->extract_integer(env, args[3]);
    if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
        return env->intern(env, "nil");

    HWND hwnd = (HWND)(intptr_t)hwnd_i;
    BOOL ok = PostMessageW(hwnd, (UINT)msg_i, (WPARAM)wparam_i, (LPARAM)lparam_i);
    return ok ? env->intern(env, "t") : env->intern(env, "nil");
}

/* ---------- Constant export helper ---------- */

static void
define_constant(emacs_env *env, const char *name, intmax_t value)
{
    emacs_value sym = env->intern(env, name);
    emacs_value val = env->make_integer(env, value);
    emacs_value set_sym = env->intern(env, "set");
    emacs_value args[] = { sym, val };
    env->funcall(env, set_sym, 2, args);
}

/* ---------- Module registration ---------- */

static void
bind_function(emacs_env *env, const char *name, ptrdiff_t min_arity,
              ptrdiff_t max_arity,
              emacs_value (*func)(emacs_env *, ptrdiff_t, emacs_value *, void *),
              const char *doc)
{
    emacs_value fn = env->make_function(env, min_arity, max_arity, func, doc, NULL);
    emacs_value sym = env->intern(env, name);
    emacs_value fset = env->intern(env, "fset");
    emacs_value args[] = { sym, fn };
    env->funcall(env, fset, 2, args);
}

int
emacs_module_init(struct emacs_runtime *rt)
{
    if ((size_t)rt->size < sizeof(*rt))
        return 1;

    emacs_env *env = rt->get_environment(rt);
    if ((size_t)env->size < sizeof(struct emacs_env_25))
        return 2;

    /* Register functions */
    bind_function(env, "w32wm--find-window", 2, 2,
                  Fw32wm_find_window,
                  "Find window by CLASS and TITLE. Either can be nil.\n"
                  "Returns HWND as integer, or 0 if not found.");

    bind_function(env, "w32wm--find-window-by-pid", 1, 1,
                  Fw32wm_find_window_by_pid,
                  "Find the main visible window of process PID.\n"
                  "Returns HWND as integer, or 0 if not found.");

    bind_function(env, "w32wm--get-top-windows", 0, 0,
                  Fw32wm_get_top_windows,
                  "Get a list of all visible top-level window HWNDs.");


    bind_function(env, "w32wm--set-parent", 2, 2,
                  Fw32wm_set_parent,
                  "Reparent CHILD-HWND under PARENT-HWND.\n"
                  "PARENT-HWND of 0 means desktop (un-parent).\n"
                  "Returns previous parent HWND.");

    bind_function(env, "w32wm--move-window", 5, 5,
                  Fw32wm_move_window,
                  "Move/resize HWND to X Y WIDTH HEIGHT (relative to parent).\n"
                  "Returns t on success, nil on failure.");

    bind_function(env, "w32wm--set-window-style", 2, 2,
                  Fw32wm_set_window_style,
                  "Set GWL_STYLE on HWND. Returns previous style.");

    bind_function(env, "w32wm--get-window-style", 1, 1,
                  Fw32wm_get_window_style,
                  "Get GWL_STYLE of HWND.");

    bind_function(env, "w32wm--set-window-ex-style", 2, 2,
                  Fw32wm_set_window_ex_style,
                  "Set GWL_EXSTYLE on HWND. Returns previous extended style.");

    bind_function(env, "w32wm--get-window-ex-style", 1, 1,
                  Fw32wm_get_window_ex_style,
                  "Get GWL_EXSTYLE of HWND.");

    bind_function(env, "w32wm--set-focus", 1, 1,
                  Fw32wm_set_focus,
                  "Set keyboard focus to HWND.\n"
                  "Returns previous focus HWND.");

    bind_function(env, "w32wm--attach-thread-input", 3, 3,
                  Fw32wm_attach_thread_input,
                  "Attach (non-nil) or detach (nil) input of TID1 and TID2.\n"
                  "Returns t on success.");

    bind_function(env, "w32wm--get-window-thread", 1, 1,
                  Fw32wm_get_window_thread,
                  "Get thread and process IDs for HWND.\n"
                  "Returns (THREAD-ID . PROCESS-ID).");

    bind_function(env, "w32wm--is-window", 1, 1,
                  Fw32wm_is_window,
                  "Check if HWND is still a valid window.\n"
                  "Returns t or nil.");

    bind_function(env, "w32wm--show-window", 2, 2,
                  Fw32wm_show_window,
                  "Show/hide/minimize/maximize HWND.\n"
                  "CMD: 0=HIDE,1=NORMAL,3=MAXIMIZE,5=SHOW,9=RESTORE.");

    bind_function(env, "w32wm--get-window-text", 1, 1,
                  Fw32wm_get_window_text,
                  "Get the title text of HWND as a string.");

    bind_function(env, "w32wm--get-window-rect", 1, 1,
                  Fw32wm_get_window_rect,
                  "Get HWND screen rect as (LEFT TOP RIGHT BOTTOM).");

    bind_function(env, "w32wm--get-client-rect", 1, 1,
                  Fw32wm_get_client_rect,
                  "Get HWND client area rect as (LEFT TOP RIGHT BOTTOM).");

    bind_function(env, "w32wm--get-current-thread-id", 0, 0,
                  Fw32wm_get_current_thread_id,
                  "Get the current (Emacs) thread ID.");

    bind_function(env, "w32wm--set-window-pos", 6, 6,
                  Fw32wm_set_window_pos,
                  "Position HWND at X Y W H with FLAGS (SWP_* bitmask).");

    bind_function(env, "w32wm--post-message", 4, 4,
                  Fw32wm_post_message,
                  "Manually post a window message MSG to HWND with WPARAM and LPARAM.");

    /* Export useful Win32 style constants */
    define_constant(env, "w32wm-WS-CHILD",             WS_CHILD);
    define_constant(env, "w32wm-WS-POPUP",             WS_POPUP);
    define_constant(env, "w32wm-WS-VISIBLE",           WS_VISIBLE);
    define_constant(env, "w32wm-WS-OVERLAPPEDWINDOW",  WS_OVERLAPPEDWINDOW);
    define_constant(env, "w32wm-WS-CAPTION",           WS_CAPTION);
    define_constant(env, "w32wm-WS-THICKFRAME",        WS_THICKFRAME);
    define_constant(env, "w32wm-WS-MINIMIZEBOX",       WS_MINIMIZEBOX);
    define_constant(env, "w32wm-WS-MAXIMIZEBOX",       WS_MAXIMIZEBOX);
    define_constant(env, "w32wm-WS-SYSMENU",           WS_SYSMENU);
    define_constant(env, "w32wm-WS-CLIPCHILDREN",      WS_CLIPCHILDREN);
    define_constant(env, "w32wm-WS-CLIPSIBLINGS",      WS_CLIPSIBLINGS);

    define_constant(env, "w32wm-WS-EX-TOOLWINDOW",    WS_EX_TOOLWINDOW);
    define_constant(env, "w32wm-WS-EX-APPWINDOW",     WS_EX_APPWINDOW);

    define_constant(env, "w32wm-SWP-NOSIZE",           SWP_NOSIZE);
    define_constant(env, "w32wm-SWP-NOMOVE",           SWP_NOMOVE);
    define_constant(env, "w32wm-SWP-NOZORDER",         SWP_NOZORDER);
    define_constant(env, "w32wm-SWP-NOCOPYBITS",       SWP_NOCOPYBITS);
    define_constant(env, "w32wm-SWP-FRAMECHANGED",     SWP_FRAMECHANGED);
    define_constant(env, "w32wm-SWP-SHOWWINDOW",       SWP_SHOWWINDOW);

    define_constant(env, "w32wm-SW-HIDE",              SW_HIDE);
    define_constant(env, "w32wm-SW-SHOW",              SW_SHOW);
    define_constant(env, "w32wm-SW-SHOWNORMAL",        SW_SHOWNORMAL);
    define_constant(env, "w32wm-SW-SHOWMAXIMIZED",     SW_SHOWMAXIMIZED);
    define_constant(env, "w32wm-SW-RESTORE",           SW_RESTORE);

    define_constant(env, "w32wm-WM-KEYDOWN",           WM_KEYDOWN);
    define_constant(env, "w32wm-WM-KEYUP",             WM_KEYUP);
    define_constant(env, "w32wm-WM-CHAR",              WM_CHAR);

    /* Provide the feature */
    emacs_value provide = env->intern(env, "provide");
    emacs_value feature = env->intern(env, "w32wm-core");
    emacs_value provide_args[] = { feature };
    env->funcall(env, provide, 1, provide_args);

    return 0;
}
