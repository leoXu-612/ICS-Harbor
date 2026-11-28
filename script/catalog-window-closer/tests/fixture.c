// Synthetic GUI: record each WM_CLOSE; leave save-prompt mode running until
// the built-in timer exits. No user files or external applications involved.
#include <stdint.h>
#include <stddef.h>
typedef void *H;
typedef unsigned U;
typedef intptr_t (*Proc)(H,U,uintptr_t,intptr_t);
typedef struct { U style; Proc proc; int extra, wndExtra; H inst, icon, cursor, brush; const wchar_t *menu,*name; } Class;
typedef struct { H w; U msg; uintptr_t wp; intptr_t lp; U time; int x,y; U reserved; } Msg;
#define API(dll,ret,name,args) __declspec(dllimport) ret name args
API(kernel32,H,GetModuleHandleW,(const wchar_t*));
API(kernel32,U,GetModuleFileNameW,(H,wchar_t*,U));
API(kernel32,H,CreateFileW,(const wchar_t*,U,U,void*,U,U,H));
API(kernel32,int,WriteFile,(H,const void*,U,U*,void*));
API(kernel32,int,CloseHandle,(H));
API(kernel32,void,ExitProcess,(U));
API(user32,unsigned short,RegisterClassW,(const Class*));
API(user32,H,CreateWindowExW,(U,const wchar_t*,const wchar_t*,U,int,int,int,int,H,H,H,void*));
API(user32,intptr_t,DefWindowProcW,(H,U,uintptr_t,intptr_t));
API(user32,int,GetMessageW,(Msg*,H,U,U));
API(user32,intptr_t,DispatchMessageW,(const Msg*));
API(user32,uintptr_t,SetTimer,(H,uintptr_t,U,void*));
API(user32,int,MessageBoxW,(H,const wchar_t*,const wchar_t*,U));

static wchar_t path[4096];
static U len;
static wchar_t mode;
static void mark(wchar_t suffix) {
    path[len]=suffix;
    H f=CreateFileW(path,4,7,0,4,0,0); // FILE_APPEND_DATA / OPEN_ALWAYS
    if(f==(H)-1) ExitProcess(4);
    U n; WriteFile(f,"1",1,&n,0); CloseHandle(f);
}
static intptr_t proc(H w,U msg,uintptr_t a,intptr_t b) {
    if(msg==0x113) ExitProcess(0);
    if(msg==16) {
        mark(L'q');
        if(mode==L'S') { MessageBoxW(w,L"Keep editing?",L"Unsaved test document",1); return 0; }
        ExitProcess(0);
    }
    return DefWindowProcW(w,msg,a,b);
}
void entry(void) {
    len=GetModuleFileNameW(0,path,4096);
    if(!len || len>4090) ExitProcess(2);
    for(U i=0;i<len;i++) if(path[i]==L'\\') mode=path[i+1];
    H inst=GetModuleHandleW(0);
    Class cls={0}; cls.proc=proc; cls.inst=inst; cls.name=L"HarborCloseTestWindow";
    if(!RegisterClassW(&cls)) ExitProcess(2);
    H w=CreateWindowExW(0,cls.name,L"Harbor close fixture",0x10cf0000,100,150,320,160,0,0,inst,0);
    if(!w || !SetTimer(w,1,300000,0)) ExitProcess(3);
    if(mode==L'T' && !CreateWindowExW(0,cls.name,L"Second document",0x10cf0000,120,170,320,160,0,0,inst,0)) ExitProcess(3);
    mark(L'r');
    Msg m; while(GetMessageW(&m,0,0,0)>0) DispatchMessageW(&m);
    ExitProcess(0);
}
