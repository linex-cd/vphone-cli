#include <stdio.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <objc/message.h>
static id msg(id o,const char*s){return ((id(*)(id,SEL))objc_msgSend)(o,sel_registerName(s));}
static void pr(id o){ if(!o){printf("(nil)\n");return;} id d=msg(o,"description"); printf("%s\n", d?((const char*(*)(id,SEL))objc_msgSend)(d,sel_registerName("UTF8String")):"(nodsc)"); }
int main(void){
    dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony",RTLD_NOW|RTLD_LOCAL);
    Class c=objc_getClass("CTTelephonyNetworkInfo");
    id o=msg(msg((id)c,"alloc"),"init");
    printf("descriptors: "); pr(msg(o,"descriptors"));
    printf("dataServiceIdentifier: "); pr(msg(o,"dataServiceIdentifier"));
    printf("providers: "); pr(msg(o,"serviceSubscriberCellularProviders"));
    return 0;
}
