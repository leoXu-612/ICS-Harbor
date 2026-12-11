// Freestanding x64 PE. Use the wrapper's Win32 desktop and public APIs only.
#include <stddef.h>
#include <stdint.h>

typedef void *Handle;
typedef uint32_t U32;
typedef int32_t I32;
typedef wchar_t W;
typedef struct { I32 left, top, right, bottom; } Rect;
typedef struct {
    U32 flags, created[2], accessed[2], modified[2], serial, sizeHigh, sizeLow, links, indexHigh, indexLow;
} FileInfo;
typedef struct {
    U32 size;
    W *reserved, *desktop, *title;
    U32 x, y, width, height, columns, rows, fill, flags;
    uint16_t show, reservedSize;
    void *reservedBytes;
    Handle input, output, error;
} StartupInfo;
typedef struct { Handle process, thread; U32 pid, tid; } ProcessInfo;
typedef struct {
    U32 size, usage, pid;
    uintptr_t heap;
    U32 module, threads, parent;
    I32 priority;
    U32 flags;
    W executable[260];
} ProcessEntry;

typedef struct Accessible Accessible;
typedef struct {
    uint16_t type, reserved[3];
    union { I32 integer; Accessible *object; void *record[2]; };
} Variant;
typedef struct {
    void *queryInterface, *addRef;
    U32 (*release)(Accessible *);
    void *dispatch[4];
    void *parent, *count, *child;
    I32 (*name)(Accessible *, Variant, W **);
    void *value, *description, *role;
    I32 (*state)(Accessible *, Variant, Variant *);
} AccessibleMethods;
struct Accessible { AccessibleMethods *methods; };

#define API(dll,ret,name,args) __declspec(dllimport) ret name args
API(kernel32,U32,GetModuleFileNameW,(Handle,W*,U32));
API(kernel32,Handle,CreateFileW,(const W*,U32,U32,void*,U32,U32,Handle));
API(kernel32,int,GetFileInformationByHandle,(Handle,FileInfo*));
API(kernel32,int,ReadFile,(Handle,void*,U32,U32*,void*));
API(kernel32,int,WriteFile,(Handle,const void*,U32,U32*,void*));
API(kernel32,int,MoveFileExW,(const W*,const W*,U32));
API(kernel32,int,CloseHandle,(Handle));
API(kernel32,int,CreateProcessW,(const W*,W*,void*,void*,int,U32,void*,const W*,StartupInfo*,ProcessInfo*));
API(kernel32,Handle,CreateThread,(void*,size_t,U32 (*)(void*),void*,U32,U32*));
API(kernel32,Handle,CreateToolhelp32Snapshot,(U32,U32));
API(kernel32,int,Process32FirstW,(Handle,ProcessEntry*));
API(kernel32,int,Process32NextW,(Handle,ProcessEntry*));
API(kernel32,Handle,OpenProcess,(U32,int,U32));
API(kernel32,int,QueryFullProcessImageNameW,(Handle,U32,W*,U32*));
API(kernel32,int,GetProcessTimes,(Handle,uint64_t*,uint64_t*,uint64_t*,uint64_t*));
API(kernel32,int,CompareStringOrdinal,(const W*,int,const W*,int,int));
API(kernel32,void,GetSystemTimeAsFileTime,(uint64_t*));
API(kernel32,uint64_t,GetTickCount64,(void));
API(kernel32,U32,WaitForSingleObject,(Handle,U32));
API(kernel32,void,Sleep,(U32));
API(kernel32,void,ExitProcess,(U32));
API(user32,int,EnumWindows,(int (*)(Handle,intptr_t),intptr_t));
API(user32,int,EnumChildWindows,(Handle,int (*)(Handle,intptr_t),intptr_t));
API(user32,U32,GetWindowThreadProcessId,(Handle,U32*));
API(user32,int,IsWindowVisible,(Handle));
API(user32,int,IsWindowEnabled,(Handle));
API(user32,int,IsIconic,(Handle));
API(user32,Handle,GetWindow,(Handle,U32));
API(user32,int,GetWindowRect,(Handle,Rect*));
API(user32,int,GetWindowTextW,(Handle,W*,int));
API(user32,int,ShowWindowAsync,(Handle,int));
API(user32,int,SetForegroundWindow,(Handle));
API(user32,Handle,GetForegroundWindow,(void));
API(ole32,I32,CoInitializeEx,(void*,U32));
API(ole32,void,CoUninitialize,(void));
API(oleacc,I32,AccessibleObjectFromWindow,(Handle,U32,const void*,void**));
API(oleacc,I32,AccessibleChildren,(Accessible*,I32,I32,Variant*,I32*));
API(oleaut32,void,SysFreeString,(W*));
API(oleaut32,I32,VariantClear,(Variant*));

enum {
    PATH_CAP = 1024, WAIT_TIMEOUT = 258, SW_SHOWNOACTIVATE = 4, SW_SHOWMINNOACTIVE = 7, SW_RESTORE = 9,
    OBJID_CLIENT = 0xfffffffcU, VT_I4 = 3, VT_DISPATCH = 9,
    STATE_UNAVAILABLE = 1, STATE_INVISIBLE = 0x8000, STATE_OFFSCREEN = 0x10000,
    LIBRARY = 1, HOME = 2, COLLECTIONS = 4, ALL_CONTROLS = LIBRARY | HOME | COLLECTIONS
};
static const W steamRoot[] = L"C:\\Program Files (x86)\\Steam";
static const W steamExe[] = L"C:\\Program Files (x86)\\Steam\\Steam.exe";
static W command[] = L"\"C:\\Program Files (x86)\\Steam\\Steam.exe\" steam://open/games";
static W location[PATH_CAP], staging[PATH_CAP], image[PATH_CAP];
static U32 leaf, steamPID;
static Handle steam;
static uint64_t steamCreated;

static int equal(const W *a, const W *b) { return CompareStringOrdinal(a,-1,b,-1,1) == 2; }
static int prefix(const W *value, const W *expected, int length) {
    return CompareStringOrdinal(value,length,expected,length,1) == 2;
}
static void filename(W *out, const W *name) {
    for (U32 i = 0; (out[leaf+i] = name[i]); i++) {}
}
static Handle openFile(const W *name, U32 access, U32 disposition) {
    filename(location,name);
    return CreateFileW(location,access,7,0,disposition,0,0);
}
static int readSidecar(const W *name, void *data, U32 size) {
    Handle file = openFile(name,0x80000000U,3);
    if (file == (Handle)-1) return 0;
    U32 count = 0;
    int ok = ReadFile(file,data,size,&count,0);
    CloseHandle(file);
    return ok && count == size;
}
static int publish(const W *name, const void *data, U32 size) {
    Handle file = openFile(L".writing",0x40000000U,2);
    if (file == (Handle)-1) return 0;
    U32 count = 0;
    int ok = WriteFile(file,data,size,&count,0);
    CloseHandle(file);
    filename(staging,name);
    return ok && count == size && MoveFileExW(location,staging,1);
}
static void phase(char state) { publish(L"phase",&state,1); }
static int fresh(uint64_t expires, uint64_t window) {
    uint64_t now;
    GetSystemTimeAsFileTime(&now);
    return now < expires && expires-now <= window;
}
static int leased(void) {
    uint64_t expires;
    return readSidecar(L"lease",&expires,sizeof(expires)) && fresh(expires,100000000ULL);
}

static uint64_t fileID(const W *path) {
    Handle file = CreateFileW(path,0x80,7,0,3,0x02000000,0); // FILE_READ_ATTRIBUTES, directories allowed
    if (file == (Handle)-1) return 0;
    FileInfo info;
    int result = GetFileInformationByHandle(file,&info);
    CloseHandle(file);
    return result ? ((uint64_t)info.indexHigh << 32) | info.indexLow : 0;
}
static int sameDrive(void) {
    uint64_t expected[2];
    return readSidecar(L"identity",expected,sizeof(expected)) && expected[0] && expected[1] &&
        fileID(L"C:\\") == expected[0] && fileID(steamExe) == expected[1];
}
static int processImage(Handle process) {
    U32 size = PATH_CAP;
    return QueryFullProcessImageNameW(process,0,image,&size);
}
static int steamAlreadyRunning(void) {
    Handle snapshot = CreateToolhelp32Snapshot(2,0);
    if (snapshot == (Handle)-1) return 1;
    static ProcessEntry entry;
    entry.size = sizeof(entry);
    int found = 0;
    int more = Process32FirstW(snapshot,&entry);
    if (!more) found = 1;
    for (; more; more = Process32NextW(snapshot,&entry)) {
        if (!equal(entry.executable,L"steam.exe")) continue;
        Handle process = OpenProcess(0x1000,0,entry.pid);
        found = !process || !processImage(process) || equal(image,steamExe);
        if (process) CloseHandle(process);
        if (found) break;
    }
    CloseHandle(snapshot);
    return found;
}
static uint64_t createdAt(Handle process) {
    uint64_t created, exited, kernel, user;
    return GetProcessTimes(process,&created,&exited,&kernel,&user) ? created : 0;
}
static int startSteam(void) {
    static StartupInfo startup = { .size = sizeof(StartupInfo), .flags = 1, .show = SW_SHOWNOACTIVATE };
    ProcessInfo info;
    if (!CreateProcessW(steamExe,command,0,0,0,0,0,steamRoot,&startup,&info)) return 0;
    CloseHandle(info.thread);
    steam = info.process;
    steamPID = info.pid;
    steamCreated = createdAt(steam);
    return steamCreated && processImage(steam) && equal(image,steamExe);
}

typedef struct { Handle window, process; U32 pid, tid; } Target;
static Target target, candidate;
static int count;
static int isWebHelper(void) {
    const int rootLength = (int)(sizeof(steamRoot)/sizeof(*steamRoot)) - 1;
    int length = 0, last = 0;
    for (; image[length]; length++) if (image[length] == L'\\') last = length;
    return last > rootLength && image[rootLength] == L'\\' &&
        prefix(image,steamRoot,rootLength) && equal(image+last+1,L"steamwebhelper.exe");
}
static int usable(Handle window) {
    if (!IsWindowEnabled(window) || GetWindow(window,4)) return 0;
    W title[64];
    if (!GetWindowTextW(window,title,64) || !equal(title,L"Steam")) return 0;
    Rect rect;
    return IsIconic(window) || (GetWindowRect(window,&rect) &&
        rect.right-rect.left >= 500 && rect.bottom-rect.top >= 300);
}
static int inspect(Handle window, intptr_t context) {
    (void)context;
    if (!IsWindowVisible(window) || !usable(window)) return 1;
    U32 pid = 0, tid = GetWindowThreadProcessId(window,&pid);
    if (!tid) return 1;
    Handle process = OpenProcess(0x101000,0,pid);
    if (!process) return 1;
    if (processImage(process) && ((pid == steamPID && equal(image,steamExe)) ||
        (isWebHelper() && createdAt(process) >= steamCreated))) {
        if (++count == 1) {
            candidate = (Target){window,process,pid,tid};
            return 1;
        }
    }
    CloseHandle(process);
    return 1;
}
static Target selectWindow(void) {
    count = 0;
    candidate = (Target){0};
    if (EnumWindows(inspect,0) && count == 1) return candidate;
    if (candidate.process) CloseHandle(candidate.process);
    return (Target){0};
}
static int sameWindow(Target original) {
    U32 pid = 0;
    return original.window && WaitForSingleObject(original.process,0) == WAIT_TIMEOUT &&
        GetWindowThreadProcessId(original.window,&pid) == original.tid && pid == original.pid;
}
static int blocked(Target original) {
    Handle popup = GetWindow(original.window,6); // GW_ENABLEDPOPUP
    return !IsWindowEnabled(original.window) ||
        (popup && popup != original.window && IsWindowVisible(popup));
}

static int control(const W *name) {
    if (equal(name,L"Library") || equal(name,L"库") || equal(name,L"遊戲庫")) return LIBRARY;
    if (equal(name,L"Home") || equal(name,L"主页") || equal(name,L"首頁") || equal(name,L"主頁")) return HOME;
    if (equal(name,L"Collections") || equal(name,L"Your Collections") || equal(name,L"收藏") ||
        equal(name,L"收藏夹") || equal(name,L"收藏庫") || equal(name,L"收藏庫群組")) return COLLECTIONS;
    return 0;
}

static unsigned budget;
static const uint8_t accessibleID[] = {0xe0,0x36,0x87,0x61,0x3d,0x3c,0xcf,0x11,0x81,0x0c,0x00,0xaa,0x00,0x38,0x9b,0x71};
static int scan(Accessible *node, Variant child, unsigned depth, int seen) {
    if (!budget || depth >= 24 || seen == ALL_CONTROLS) return seen;
    budget--;
    Variant state = {0};
    I32 result = node->methods->state(node,child,&state);
    int visible = result >= 0 && state.type == VT_I4 &&
        !(state.integer & (STATE_UNAVAILABLE | STATE_INVISIBLE | STATE_OFFSCREEN));
    VariantClear(&state);
    if (visible) {
        W *name = 0;
        if (node->methods->name(node,child,&name) >= 0 && name) seen |= control(name);
        SysFreeString(name);
    }
    if (child.integer || seen == ALL_CONTROLS) return seen;
    for (I32 start = 0; budget && seen != ALL_CONTROLS;) {
        Variant children[12];
        I32 obtained = 0;
        if (AccessibleChildren(node,start,12,children,&obtained) < 0 || obtained <= 0) break;
        for (I32 i = 0; i < obtained; i++) {
            Variant item = children[i];
            if (item.type == VT_DISPATCH && item.object) {
                // AccessibleChildren returns an IDispatch, not necessarily an IAccessible.
                Accessible *accessible = 0;
                I32 (*query)(Accessible*,const void*,Accessible**) =
                    (I32 (*)(Accessible*,const void*,Accessible**))item.object->methods->queryInterface;
                if (query(item.object,accessibleID,&accessible) >= 0 && accessible) {
                    seen = scan(accessible,(Variant){.type=VT_I4},depth+1,seen);
                    accessible->methods->release(accessible);
                }
            } else if (item.type == VT_I4) {
                seen = scan(node,item,depth+1,seen);
            }
            VariantClear(&children[i]);
        }
        start += obtained;
    }
    return seen;
}
static int probeWindow(Handle window, intptr_t data) {
    int *seen = (int*)data;
    Accessible *accessible = 0;
    if (IsWindowVisible(window) && AccessibleObjectFromWindow(window,OBJID_CLIENT,accessibleID,(void**)&accessible) >= 0 && accessible) {
        *seen = scan(accessible,(Variant){.type=VT_I4},0,*seen);
        accessible->methods->release(accessible);
    }
    return *seen != ALL_CONTROLS;
}
static U32 probeResult;
static U32 probeLibrary(void *window) {
    if (CoInitializeEx(0,2) < 0) return 0; // STA
    int seen = 0;
    budget = 1024;
    if (probeWindow(window,(intptr_t)&seen)) EnumChildWindows(window,probeWindow,(intptr_t)&seen);
    CoUninitialize();
    probeResult = seen == ALL_CONTROLS;
    return 0;
}

static char run(void) {
    if (!leased()) return 'X';
    if (!sameDrive()) return 'P';
    if (steamAlreadyRunning()) return 'I';
    if (!leased()) return 'X';
    if (!startSteam()) return 'E';
    uint64_t warmDeadline = GetTickCount64()+600000, nextProbe = 0, showDeadline = 0, nextPulse = 0;
    char state = 'W', published = 0;
    struct { uint64_t token, expires; } request = {0}, incoming;
    Handle probe = 0, probedWindow = 0;
    int ready = 0, samples = 0, minRequested = 0, restoreRequested = 0, interactive = 0;
    int revealing = 0;
    while (leased() && WaitForSingleObject(steam,0) == WAIT_TIMEOUT) {
        uint64_t now = GetTickCount64();
        if (readSidecar(L"reveal",&incoming,sizeof(incoming)) && incoming.token > request.token) {
            request = incoming;
            revealing = 1;
            showDeadline = 0;
        }
        if (revealing && !fresh(request.expires,310000000ULL)) revealing = 0;
        if (target.window && !sameWindow(target)) {
            if (ready) return 'L';
            CloseHandle(target.process);
            target = (Target){0};
            restoreRequested = 0;
            samples = 0;
        }
        if (!target.window && !probe) target = selectWindow();
        if (probe && WaitForSingleObject(probe,0) != WAIT_TIMEOUT) {
            CloseHandle(probe);
            probe = 0;
            if (probeResult && target.window == probedWindow && sameWindow(target) &&
                IsWindowVisible(target.window) && !IsIconic(target.window) && usable(target.window)) {
                ready = ++samples >= 2;
            } else {
                samples = 0;
            }
            nextProbe = now+500;
        }
        if (state != 'R' && state != 'V' && now >= warmDeadline) return 'T';

        int actionable = sameWindow(target) && usable(target.window) && !blocked(target);
        int visible = actionable && IsWindowVisible(target.window);
        if (state == 'R' && !revealing && visible && !IsIconic(target.window)) interactive = 1;
        if (revealing && actionable && (ready || visible)) {
            if (!showDeadline) {
                if (!visible || IsIconic(target.window)) ShowWindowAsync(target.window,SW_RESTORE);
                showDeadline = now+1800;
            }
            if (IsWindowVisible(target.window) && !IsIconic(target.window)) {
                SetForegroundWindow(target.window);
                if (GetForegroundWindow() == target.window) {
                    publish(state == 'R' ? L"shown" : L"opened",&request.token,sizeof(request.token));
                    revealing = 0;
                    interactive = 1;
                }
            }
            if (revealing && now >= showDeadline) {
                publish(L"unfocused",&request.token,sizeof(request.token));
                revealing = 0;
                interactive |= !IsIconic(target.window);
            }
        }

        if (!ready && visible && !probe && now >= nextProbe) {
            if (IsIconic(target.window) && !restoreRequested && !revealing) {
                // Paint once at the normal size without explicitly taking focus.
                ShowWindowAsync(target.window,SW_SHOWNOACTIVATE);
                restoreRequested = 1;
            } else if (!IsIconic(target.window)) {
                probedWindow = target.window;
                probeResult = 0;
                probe = CreateThread(0,0,probeLibrary,probedWindow,0,0);
            }
            nextProbe = now+500;
        }

        if (ready && interactive) {
            state = 'V';
        } else if (ready && !revealing && visible && state != 'R') {
            if (IsIconic(target.window)) state = 'R';
            else if (!minRequested) minRequested = ShowWindowAsync(target.window,SW_SHOWMINNOACTIVE);
        } else if (!ready) {
            state = target.window ? 'C' : 'W';
        }
        if (state != published || now >= nextPulse) {
            if (publish(L"phase",&state,1)) {
                published = state;
                nextPulse = now+2000;
            }
        }
        Sleep(40);
    }
    return 'X';
}

void entry(void) {
    U32 size = GetModuleFileNameW(0,location,PATH_CAP);
    if (!size || size >= PATH_CAP-16) ExitProcess(2);
    for (U32 i = 0; i < size; i++) if (location[i] == L'\\') leaf = i+1;
    if (!leaf) ExitProcess(2);
    for (U32 i = 0; i < leaf; i++) staging[i] = location[i];
    phase(run());
    ExitProcess(0); // The separate Steam process is never terminated by Harbor.
}
