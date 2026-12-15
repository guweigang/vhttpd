#pragma once
#include <stdint.h>

typedef struct workbench_log_resources {
    uint64_t bytes;
    uint32_t handles, gdi, user;
} workbench_log_resources;

#ifdef _WIN32
#include <windows.h>
#include <psapi.h>
static int workbench_log_sample(workbench_log_resources *sample) {
    HANDLE process = GetCurrentProcess();
    PROCESS_MEMORY_COUNTERS_EX memory = {0};
    memory.cb = sizeof(memory);
    DWORD handles = 0;
    if (!GetProcessMemoryInfo(process, (PROCESS_MEMORY_COUNTERS *)&memory, sizeof(memory)) ||
        !GetProcessHandleCount(process, &handles)) return 0;
    sample->handles = handles;
    sample->bytes = memory.PrivateUsage;
    sample->gdi = GetGuiResources(process, GR_GDIOBJECTS);
    sample->user = GetGuiResources(process, GR_USEROBJECTS);
    return sample->gdi != 0 && sample->user != 0;
}
#elif defined(__APPLE__)
#include <mach/mach.h>
#include <libproc.h>
#include <unistd.h>
static int workbench_log_sample(workbench_log_resources *sample) {
    task_vm_info_data_t memory = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&memory, &count) != KERN_SUCCESS) return 0;
    sample->bytes = memory.phys_footprint;
    struct proc_fdinfo descriptors[2048];
    int used = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, descriptors, sizeof(descriptors));
    if (used <= 0 || (size_t)used >= sizeof(descriptors)) return 0;
    sample->handles = (uint32_t)((size_t)used / sizeof(descriptors[0]));
    return sample->handles != 0;
}
#else
static int workbench_log_sample(workbench_log_resources *sample) { return 0; }
#endif
