// Freestanding x64 PE; only the imports declared below are linked.
#include <stdint.h>
#include <stddef.h>
typedef void *Handle;
typedef uint32_t U32;
typedef wchar_t W;
typedef struct { int32_t left, top, right, bottom; } Rect;
#define API(dll,ret,name,args) __declspec(dllimport) ret name args
API(kernel32,U32,GetModuleFileNameW,(Handle,W*,U32));
API(kernel32,Handle,GetModuleHandleW,(const W*));
API(kernel32,Handle,GetProcAddress,(Handle,const char*));
API(kernel32,Handle,CreateFileW,(const W*,U32,U32,void*,U32,U32,Handle));
API(kernel32,int,ReadFile,(Handle,void*,U32,U32*,void*));
API(kernel32,int,WriteFile,(Handle,const void*,U32,U32*,void*));
API(kernel32,int,CloseHandle,(Handle));
API(kernel32,Handle,OpenThread,(U32,int,U32));
API(kernel32,Handle,OpenProcess,(U32,int,U32));
API(kernel32,U32,GetProcessIdOfThread,(Handle));
API(kernel32,int,QueryFullProcessImageNameW,(Handle,U32,W*,U32*));
API(kernel32,int,CompareStringOrdinal,(const W*,int,const W*,int,int));
API(kernel32,void,GetSystemTimeAsFileTime,(uint64_t*));
API(kernel32,U32,WaitForSingleObject,(Handle,U32));
API(kernel32,void,Sleep,(U32));
API(kernel32,void,ExitProcess,(U32));
API(user32,int,EnumWindows,(int (*)(Handle,intptr_t),intptr_t));
API(user32,U32,GetWindowThreadProcessId,(Handle,U32*));
API(user32,int,IsWindowVisible,(Handle));
API(user32,int,IsWindowEnabled,(Handle));
API(user32,Handle,GetWindow,(Handle,U32));
API(user32,int,GetWindowLongW,(Handle,int));
API(user32,int,GetWindowRect,(Handle,Rect*));
API(user32,int,GetClassNameW,(Handle,W*,int));
API(user32,int,PostMessageW,(Handle,U32,uintptr_t,intptr_t));

enum { CAP=32768, WM_CLOSE=16 };
static W location[CAP], image[CAP];
static unsigned leaf;
static struct { uint64_t expires; U32 pid; W path[CAP]; } request;

static Handle sidecar(const W *name,U32 access,U32 disposition) {
    for (unsigned i=0; (location[leaf+i]=name[i]); i++) {}
    return CreateFileW(location,access,7,0,disposition,0,0);
}
static int record(const W *name,char code) {
    Handle f=sidecar(name,0x40000000,1); // GENERIC_WRITE, CREATE_NEW
    if (f==(Handle)-1) return 0;
    U32 n=0;
    int ok=WriteFile(f,&code,1,&n,0);
    CloseHandle(f);
    return ok && n==1;
}
static int fresh(void) {
    uint64_t now;
    GetSystemTimeAsFileTime(&now);
    return now < request.expires && request.expires-now <= 410000000; // at most 41s
}
static int equal(const W *a,const W *b) { return CompareStringOrdinal(a,-1,b,-1,1)==2; }

// Wine 11.0 get_thread_times (read-only), not a Windows information class.
// Never issue this private request on an unrecognized engine. See README.
static U32 (*server_call)(void *);
static int supported(void) {
    char *module=GetModuleHandleW(L"ntdll.dll");
    if (!module) return 0;
    const char *nt=module+*(const U32*)(module+0x3c);
    if (*(const U32*)nt!=0x4550 || *(const U32*)(nt+8)!=0x6abdb3ae ||
        *(const U32*)(nt+24+56)!=700416) return 0;
    server_call=(U32(*)(void*))GetProcAddress(module,"wine_server_call");
    return server_call!=0;
}
static U32 unix_pid(Handle thread) {
    static struct { U32 message[16], count, pad; void *reply_data; uintptr_t iovec[10]; } call;
    for (unsigned i=0;i<16;i++) ((volatile U32*)call.message)[i]=0;
    call.message[0]=15; // REQ_get_thread_times
    call.message[3]=(U32)(uintptr_t)thread;
    return server_call(&call)==0 ? call.message[6] : 0;
}
static U32 target;
static Handle process, window;
static U32 windowThread;
static int blocked, count;

// On the first pass also resolve the Win32 process from a live window thread.
// OpenProcess pins the object/ID across the host's final identity check.
static int inspect(Handle w,intptr_t unused) {
    (void)unused;
    U32 pid=0,tid=GetWindowThreadProcessId(w,&pid);
    if (!tid || !pid || (target && target!=pid) || !IsWindowVisible(w)) return 1;
    if (!target) {
        Handle thread=OpenThread(0x0800,0,tid); // THREAD_QUERY_LIMITED_INFORMATION
        if (!thread) return 1;
        if (GetProcessIdOfThread(thread)==pid && unix_pid(thread)==request.pid) {
            process=OpenProcess(0x101000,0,pid); // SYNCHRONIZE | QUERY_LIMITED_INFORMATION
            U32 size=CAP;
            if (!process || !QueryFullProcessImageNameW(process,0,image,&size) || !equal(image,request.path))
                blocked=1;
            target=pid;
        }
        CloseHandle(thread);
        if (!target) return 1;
    }
    W cls[256];
    if (!GetClassNameW(w,cls,256) || equal(cls,L"#32770") || (GetWindowLongW(w,-20)&1)) { blocked=1; return 1; }
    if (GetWindow(w,4) || (GetWindowLongW(w,-16)&0x40000000) ||
        (GetWindowLongW(w,-20)&(0x80|0x08000000))) return 1; // owned/child/tool/noactivate
    Rect r;
    if (!IsWindowEnabled(w) || !GetWindowRect(w,&r)) { blocked=1; return 1; }
    if (r.right<=r.left || r.bottom<=r.top) return 1;
    window=w; windowThread=tid; count++;
    return 1;
}
static char select_window(void) {
    count=0; blocked=0;
    if (!EnumWindows(inspect,0) || blocked) return 'B';
    return count==1 ? 'Y' : count ? 'A' : 'N';
}
static char run(void) {
    Handle f=sidecar(L"request.bin",0x80000000,3);
    if (f==(Handle)-1) return 'I';
    U32 n=0;
    int ok=ReadFile(f,&request,sizeof(request),&n,0);
    CloseHandle(f);
    if (!ok || n<20 || n%2 || n>12+2*(CAP-1) || !request.pid || !fresh()) return 'I';
    request.path[(n-12)/2]=0;
    if (!supported()) return 'U';
    char code=select_window();
    if (code!='Y') return code;
    Handle original=window;
    U32 tid=windowThread;
    if (!record(L"ready",'R')) return 'I';
    for (;;) {
        if (!fresh()) return 'N';
        Handle go=sidecar(L"go",0x80000000,3);
        if (go!=(Handle)-1) {
            uint64_t until=0;
            int valid=ReadFile(go,&until,sizeof(until),&n,0) && n==sizeof(until);
            CloseHandle(go);
            if (!valid) return 'I';
            if (until<request.expires) request.expires=until;
            break;
        }
        Sleep(25);
    }
    if (!fresh() || WaitForSingleObject(process,0)!=258) return 'N';
    code=select_window();
    if (code!='Y') return code;
    if (window!=original || windowThread!=tid || !fresh()) return 'B';
    // Enqueue only; the application owns its prompts and may veto closing.
    return PostMessageW(window,WM_CLOSE,0,0) ? 'Q' : 'F';
}
void entry(void) {
    U32 n=GetModuleFileNameW(0,location,CAP);
    if (!n || n>=CAP-16) ExitProcess(2);
    for (U32 i=0;i<n;i++) if (location[i]==L'\\') leaf=i+1;
    if (!leaf) ExitProcess(2);
    char code=run();
    record(L"status",code);
    ExitProcess(code=='Q'?0:1);
}
