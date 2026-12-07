// simfixnumber.c — answer the private phone-number SPI from simfix.plist.
//
// `_CTServerConnectionCopyPhoneNumber(conn, CFTypeRef *out, void *context)`
// (signature verified in-guest) is a C import of the app executable bound to
// CoreTelephony in the dyld shared cache. SimFix is dlopened after launch, so
// dyld __interpose does not apply and dyld_dynamic_interpose does not exist on
// this base; instead rebind the symbol's lazy/non-lazy pointer slots in the
// app's own (non-cache, non-auth) images, fishhook-style. Apps that resolve the
// symbol with dlsym bypass the slots and still see the real (empty) answer.
//
// With Enabled + PhoneNumber in /var/db/vphone/simfix.plist the copy function
// answers 0 and a retained CFString of the configured number; otherwise it
// forwards to the original implementation.

#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <os/log.h>

#define VP_NUMBER_CONFIG "/var/db/vphone/simfix.plist"
// dlsym name (one leading underscore) vs the asm symbol in strtab (two).
#define VP_NUMBER_DLSYM "_CTServerConnectionCopyPhoneNumber"
#define VP_NUMBER_SYMBOL "__CTServerConnectionCopyPhoneNumber"

typedef long long (*VPNumberCopyFn)(void *, CFTypeRef *, void *);
static VPNumberCopyFn vpOrigCopyNumber;

static CFStringRef vpConfiguredNumber(void) {
    CFDictionaryRef config = NULL;
    CFDataRef data = NULL;
    int fd = open(VP_NUMBER_CONFIG, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return NULL;
    struct stat info;
    if (fstat(fd, &info) == 0 && info.st_size > 0 && info.st_size <= 64 * 1024) {
        void *bytes = malloc((size_t)info.st_size);
        if (bytes) {
            ssize_t got = pread(fd, bytes, (size_t)info.st_size, 0);
            if (got == info.st_size)
                data = CFDataCreateWithBytesNoCopy(NULL, bytes, (CFIndex)got, kCFAllocatorNull);
            else
                free(bytes);
        }
    }
    close(fd);
    if (!data)
        return NULL;
    config = CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL);
    CFRelease(data);
    if (!config)
        return NULL;
    CFStringRef number = NULL;
    CFBooleanRef enabled = CFDictionaryGetValue(config, CFSTR("Enabled"));
    if (enabled == kCFBooleanTrue) {
        CFStringRef value = CFDictionaryGetValue(config, CFSTR("PhoneNumber"));
        if (value && CFGetTypeID(value) == CFStringGetTypeID() && CFStringGetLength(value) > 0)
            number = CFRetain(value);
    }
    CFRelease(config);
    return number;
}

static long long vpCopyPhoneNumber(void *conn, CFTypeRef *out, void *context) {
    os_log(OS_LOG_DEFAULT, "VPSimFixNumber copy called");
    CFStringRef number = vpConfiguredNumber();
    if (number) {
        if (out)
            *out = number; // retained above, caller releases
        else
            CFRelease(number);
        return 0;
    }
    return vpOrigCopyNumber ? vpOrigCopyNumber(conn, out, context) : 0x1600000001LL;
}

// MARK: - fishhook-style rebind of non-auth pointer sections

static void vpRebindImage(const struct mach_header_64 *mh, intptr_t slide) {
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    uintptr_t linkedit = 0;
    const struct load_command *lc = (const struct load_command *)(mh + 1);
    for (unsigned i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SYMTAB)
            symtab = (const struct symtab_command *)lc;
        else if (lc->cmd == LC_DYSYMTAB)
            dysymtab = (const struct dysymtab_command *)lc;
        else if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *sc = (const struct segment_command_64 *)lc;
            if (strcmp(sc->segname, "__LINKEDIT") == 0)
                linkedit = (uintptr_t)slide + sc->vmaddr - sc->fileoff;
        }
        lc = (const struct load_command *)((const char *)lc + lc->cmdsize);
    }
    if (!symtab || !dysymtab || !linkedit || !dysymtab->nindirectsyms) {
        return;
    }
    const struct nlist_64 *syms = (const struct nlist_64 *)(linkedit + symtab->symoff);
    const char *strings = (const char *)(linkedit + symtab->stroff);
    const uint32_t *indirect = (const uint32_t *)(linkedit + dysymtab->indirectsymoff);
    lc = (const struct load_command *)(mh + 1);
    for (unsigned i = 0; i < mh->ncmds; i++) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *sc = (const struct segment_command_64 *)lc;
            const struct section_64 *sections = (const struct section_64 *)(sc + 1);
            for (unsigned j = 0; j < sc->nsects; j++) {
                uint32_t type = sections[j].flags & SECTION_TYPE;
                // Only lazy pointer slots (__la_symbol_ptr, writable __DATA).
                // Non-lazy __got lives in __DATA_CONST, read-only after dyld
                // binds it (max protection read-only; vm_protect cannot upgrade).
                if (type != S_LAZY_SYMBOL_POINTERS)
                    continue;
                uint32_t count = (uint32_t)(sections[j].size / sizeof(void *));
                if (sections[j].reserved1 + count > dysymtab->nindirectsyms)
                    continue;
                void **slots = (void **)((uintptr_t)slide + sections[j].addr);
                for (uint32_t k = 0; k < count; k++) {
                    uint32_t index = indirect[sections[j].reserved1 + k];
                    if (index == INDIRECT_SYMBOL_ABS || index == INDIRECT_SYMBOL_LOCAL ||
                        index >= symtab->nsyms)
                        continue;
                    const char *name = strings + syms[index].n_un.n_strx;
                    if (strcmp(name, VP_NUMBER_SYMBOL) == 0) {
                        slots[k] = (void *)vpCopyPhoneNumber;
                        os_log(OS_LOG_DEFAULT, "VPSimFixNumber rebound slot in %{public}s", name);
                    }
                }
            }
        }
        lc = (const struct load_command *)((const char *)lc + lc->cmdsize);
    }
}

static Boolean vpIsAppImage(const char *name) {
    return name && (strstr(name, "/var/containers/Bundle/") || strstr(name, "/Applications/"));
}

static void vpImageAdded(const struct mach_header *header, intptr_t slide) {
    // Only app images carry rebindable non-auth imports of the SPI; the cache
    // and system dylibs are skipped (and our own image, to avoid self-hooks).
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        if (_dyld_get_image_header(i) == header) {
            const char *name = _dyld_get_image_name(i);
            if (i == 0 || vpIsAppImage(name))
                vpRebindImage((const struct mach_header_64 *)header, slide);
            return;
        }
    }
}

__attribute__((constructor)) static void vpNumberInitialize(void) {
    vpOrigCopyNumber = (VPNumberCopyFn)dlsym(RTLD_DEFAULT, VP_NUMBER_DLSYM);
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        if (i == 0 || vpIsAppImage(name))
            vpRebindImage((const struct mach_header_64 *)_dyld_get_image_header(i),
                          _dyld_get_image_vmaddr_slide(i));
    }
    _dyld_register_func_for_add_image(vpImageAdded);
}