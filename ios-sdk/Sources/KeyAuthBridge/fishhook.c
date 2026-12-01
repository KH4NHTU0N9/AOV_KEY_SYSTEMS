// ios-sdk/Sources/KeyAuthBridge/fishhook.c
// Derived from Facebook fishhook (BSD-3-Clause), hardened for non-jailbroken iOS __DATA_CONST safety.
#include "fishhook.h"

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#ifdef __LP64__
typedef struct mach_header_64 kt_mach_header_t;
typedef struct segment_command_64 kt_segment_command_t;
typedef struct section_64 kt_section_t;
typedef struct nlist_64 kt_nlist_t;
#define KT_LC_SEGMENT LC_SEGMENT_64
#define KT_MH_MAGIC MH_MAGIC_64
#else
typedef struct mach_header kt_mach_header_t;
typedef struct segment_command kt_segment_command_t;
typedef struct section kt_section_t;
typedef struct nlist kt_nlist_t;
#define KT_LC_SEGMENT LC_SEGMENT
#define KT_MH_MAGIC MH_MAGIC
#endif

struct kt_rebindings_entry {
    struct kt_rebinding *rebindings;
    size_t rebindings_nel;
    struct kt_rebindings_entry *next;
};

static struct kt_rebindings_entry *_kt_rebindings_head = NULL;
static pthread_mutex_t _kt_rebindings_lock = PTHREAD_MUTEX_INITIALIZER;

static int prepend_rebindings(struct kt_rebindings_entry **head,
                              struct kt_rebinding rebindings[],
                              size_t nel) {
    struct kt_rebindings_entry *new_entry = (struct kt_rebindings_entry *)malloc(sizeof(struct kt_rebindings_entry));
    if (!new_entry) return -1;
    new_entry->rebindings = (struct kt_rebinding *)malloc(sizeof(struct kt_rebinding) * nel);
    if (!new_entry->rebindings) {
        free(new_entry);
        return -1;
    }
    memcpy(new_entry->rebindings, rebindings, sizeof(struct kt_rebinding) * nel);
    new_entry->rebindings_nel = nel;
    new_entry->next = *head;
    *head = new_entry;
    return 0;
}

static void perform_rebinding_with_section(struct kt_rebindings_entry *rebindings,
                                           kt_section_t *section,
                                           intptr_t slide,
                                           kt_nlist_t *symtab,
                                           char *strtab,
                                           uint32_t *indirect_symtab,
                                           bool is_writable_seg,
                                           bool restore_readonly) {
    uint32_t *indirect_symbol_indices = indirect_symtab + section->reserved1;
    void **indirect_symbol_bindings = (void **)((uintptr_t)slide + section->addr);
    bool changed_prot = is_writable_seg;
    bool did_vm_protect = false;
    vm_address_t prot_start = 0;
    vm_size_t prot_len = 0;

    for (uint32_t i = 0; i < section->size / sizeof(void *); i++) {
        uint32_t symtab_index = indirect_symbol_indices[i];
        if (symtab_index == INDIRECT_SYMBOL_ABS || symtab_index == INDIRECT_SYMBOL_LOCAL ||
            symtab_index == (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) {
            continue;
        }
        uint32_t strtab_offset = symtab[symtab_index].n_un.n_strx;
        char *symbol_name = strtab + strtab_offset;
        if (symbol_name[0] == '\0' || symbol_name[1] == '\0') {
            continue;
        }
        for (struct kt_rebindings_entry *cur = rebindings; cur != NULL; cur = cur->next) {
            for (size_t j = 0; j < cur->rebindings_nel; j++) {
                if (strcmp(&symbol_name[1], cur->rebindings[j].name) != 0) {
                    continue;
                }
                if (cur->rebindings[j].replaced != NULL &&
                    *(cur->rebindings[j].replaced) == NULL &&
                    indirect_symbol_bindings[i] != cur->rebindings[j].replacement) {
                    *(cur->rebindings[j].replaced) = indirect_symbol_bindings[i];
                }
                if (!changed_prot) {
                    prot_start = trunc_page((vm_address_t)indirect_symbol_bindings);
                    vm_address_t page_end = round_page((vm_address_t)indirect_symbol_bindings + (vm_size_t)section->size);
                    prot_len = page_end > prot_start ? (page_end - prot_start) : vm_page_size;
                    kern_return_t kr = vm_protect(
                        mach_task_self(),
                        prot_start,
                        prot_len,
                        0,
                        VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY
                    );
                    if (kr != KERN_SUCCESS) {
                        // Skip strictly read-only sections safely on jailed iOS
                        return;
                    }
                    changed_prot = true;
                    did_vm_protect = true;
                }
                indirect_symbol_bindings[i] = cur->rebindings[j].replacement;
                goto next_slot;
            }
        }
    next_slot:;
    }

    if (did_vm_protect && restore_readonly && prot_len > 0) {
        vm_protect(mach_task_self(), prot_start, prot_len, 0, VM_PROT_READ);
    }
}

static void rebind_symbols_for_image(struct kt_rebindings_entry *rebindings,
                                     const struct mach_header *header,
                                     intptr_t slide) {
    if (!header || header->magic != KT_MH_MAGIC) {
        return;
    }

    kt_segment_command_t *cur_seg_cmd = NULL;
    kt_segment_command_t *linkedit_segment = NULL;
    struct symtab_command *symtab_cmd = NULL;
    struct dysymtab_command *dysymtab_cmd = NULL;

    uintptr_t cur = (uintptr_t)header + sizeof(kt_mach_header_t);
    const kt_mach_header_t *mh = (const kt_mach_header_t *)header;
    uintptr_t cmds_end = cur + (uintptr_t)mh->sizeofcmds;
    if (cmds_end < cur) {
        return;
    }
    for (uint32_t i = 0; i < mh->ncmds; i++, cur += cur_seg_cmd->cmdsize) {
        if (cur + sizeof(struct load_command) > cmds_end) {
            return;
        }
        cur_seg_cmd = (kt_segment_command_t *)cur;
        if (cur_seg_cmd->cmdsize < sizeof(struct load_command) || cur + cur_seg_cmd->cmdsize > cmds_end) {
            return;
        }
        if (cur_seg_cmd->cmd == KT_LC_SEGMENT) {
            if (cur_seg_cmd->cmdsize >= sizeof(kt_segment_command_t) &&
                strcmp(cur_seg_cmd->segname, SEG_LINKEDIT) == 0) {
                linkedit_segment = cur_seg_cmd;
            }
        } else if (cur_seg_cmd->cmd == LC_SYMTAB) {
            if (cur_seg_cmd->cmdsize >= sizeof(struct symtab_command)) {
                symtab_cmd = (struct symtab_command *)cur_seg_cmd;
            }
        } else if (cur_seg_cmd->cmd == LC_DYSYMTAB) {
            if (cur_seg_cmd->cmdsize >= sizeof(struct dysymtab_command)) {
                dysymtab_cmd = (struct dysymtab_command *)cur_seg_cmd;
            }
        }
    }

    if (!symtab_cmd || !dysymtab_cmd || !linkedit_segment || !dysymtab_cmd->nindirectsyms) {
        return;
    }

    uintptr_t linkedit_base = (uintptr_t)slide + linkedit_segment->vmaddr - linkedit_segment->fileoff;
    kt_nlist_t *symtab = (kt_nlist_t *)(linkedit_base + symtab_cmd->symoff);
    char *strtab = (char *)(linkedit_base + symtab_cmd->stroff);
    uint32_t *indirect_symtab = (uint32_t *)(linkedit_base + dysymtab_cmd->indirectsymoff);

    cur = (uintptr_t)header + sizeof(kt_mach_header_t);
    for (uint32_t i = 0; i < mh->ncmds; i++, cur += cur_seg_cmd->cmdsize) {
        if (cur + sizeof(struct load_command) > cmds_end) {
            return;
        }
        cur_seg_cmd = (kt_segment_command_t *)cur;
        if (cur_seg_cmd->cmdsize < sizeof(struct load_command) || cur + cur_seg_cmd->cmdsize > cmds_end) {
            return;
        }
        if (cur_seg_cmd->cmd != KT_LC_SEGMENT || cur_seg_cmd->cmdsize < sizeof(kt_segment_command_t)) {
            continue;
        }
        bool is_data = (strcmp(cur_seg_cmd->segname, SEG_DATA) == 0);
        bool is_data_const = (strcmp(cur_seg_cmd->segname, "__DATA_CONST") == 0);
        if (!is_data && !is_data_const) {
            continue;
        }
        // Only assume directly writable for __DATA when SG_READ_ONLY (0x10) is not set and VM_PROT_WRITE is active.
        bool writable = is_data && ((cur_seg_cmd->initprot & VM_PROT_WRITE) != 0) && ((cur_seg_cmd->flags & 0x10) == 0);
        for (uint32_t j = 0; j < cur_seg_cmd->nsects; j++) {
            kt_section_t *sect = (kt_section_t *)(cur + sizeof(kt_segment_command_t)) + j;
            if ((uintptr_t)(sect + 1) > cur + cur_seg_cmd->cmdsize) {
                break;
            }
            uint8_t stype = (uint8_t)(sect->flags & SECTION_TYPE);
            if (stype == S_LAZY_SYMBOL_POINTERS || stype == S_NON_LAZY_SYMBOL_POINTERS) {
                bool restore_readonly = is_data_const && (stype != S_LAZY_SYMBOL_POINTERS);
                perform_rebinding_with_section(rebindings, sect, slide, symtab, strtab, indirect_symtab, writable, restore_readonly);
            }
        }
    }
}

static void _kt_rebind_callback(const struct mach_header *header, intptr_t slide) {
    pthread_mutex_lock(&_kt_rebindings_lock);
    struct kt_rebindings_entry *head = _kt_rebindings_head;
    pthread_mutex_unlock(&_kt_rebindings_lock);
    rebind_symbols_for_image(head, header, slide);
}

int kt_rebind_symbols(struct kt_rebinding rebindings[], size_t rebindings_nel) {
    pthread_mutex_lock(&_kt_rebindings_lock);
    int retval = prepend_rebindings(&_kt_rebindings_head, rebindings, rebindings_nel);
    if (retval < 0) {
        pthread_mutex_unlock(&_kt_rebindings_lock);
        return retval;
    }
    bool is_first = (_kt_rebindings_head->next == NULL);
    pthread_mutex_unlock(&_kt_rebindings_lock);

    if (is_first) {
        _dyld_register_func_for_add_image(_kt_rebind_callback);
    } else {
        uint32_t c = _dyld_image_count();
        for (uint32_t i = 0; i < c; i++) {
            _kt_rebind_callback(_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i));
        }
    }
    return 0;
}
