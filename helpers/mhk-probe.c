// mhk-probe — one tab-separated line per process, for mac-healthkit's collectors.
//
//   pid  ppid  start_sec  footprint_bytes  cpu_ns  billed_energy  wakeups  path
//
// footprint is phys_footprint (Activity Monitor's "Memory" column, includes
// compressed memory, unlike ps RSS). cpu_ns is lifetime user+system CPU.
// billed_energy is the kernel's lifetime energy estimate (relative units).
// Fields that can't be read (other users' processes without root) print "-".
// Uses only public libproc APIs; runs in a few milliseconds; never needs root.
//
// Build: cc -O2 -o mhk-probe mhk-probe.c
// Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit — GPL-3.0
#include <libproc.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>

int main(void) {
  mach_timebase_info_data_t tb;
  mach_timebase_info(&tb);

  int bytes = proc_listpids(PROC_ALL_PIDS, 0, NULL, 0);
  if (bytes <= 0) return 1;
  pid_t *pids = calloc((size_t)bytes / sizeof(pid_t) + 64, sizeof(pid_t));
  if (!pids) return 1;
  int n = proc_listpids(PROC_ALL_PIDS, 0, pids, bytes + 64 * (int)sizeof(pid_t)) / (int)sizeof(pid_t);

  char path[PROC_PIDPATHINFO_MAXSIZE];
  for (int i = 0; i < n; i++) {
    pid_t pid = pids[i];
    if (pid <= 0) continue;

    struct proc_bsdinfo bi;
    long long ppid = -1, start = -1;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bi, sizeof bi) == (int)sizeof bi) {
      ppid = bi.pbi_ppid;
      start = (long long)bi.pbi_start_tvsec;
    }
    if (proc_pidpath(pid, path, sizeof path) <= 0) path[0] = '\0';

    struct rusage_info_v4 ru;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ru) == 0) {
      unsigned long long cpu_ns = (ru.ri_user_time + ru.ri_system_time) * tb.numer / tb.denom;
      printf("%d\t%lld\t%lld\t%llu\t%llu\t%llu\t%llu\t%s\n", pid, ppid, start,
             (unsigned long long)ru.ri_phys_footprint, cpu_ns,
             (unsigned long long)ru.ri_billed_energy,
             (unsigned long long)(ru.ri_pkg_idle_wkups + ru.ri_interrupt_wkups), path);
    } else {
      printf("%d\t%lld\t%lld\t-\t-\t-\t-\t%s\n", pid, ppid, start, path);
    }
  }
  free(pids);
  return 0;
}
