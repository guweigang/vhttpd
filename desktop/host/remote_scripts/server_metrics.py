"""Read Linux system counters without changing files or starting an agent."""
import json
import os
from pathlib import Path


def sample():
    rows = Path('/proc/stat').read_text().splitlines()
    cpu = [int(value) for value in rows[0].split()[1:9]]
    memory = {key: int(value.split()[0]) * 1024
              for line in Path('/proc/meminfo').read_text().splitlines()
              for key, _, value in [line.partition(':')]}
    load = [float(value) for value in Path('/proc/loadavg').read_text().split()[:3]]
    result = dict(uptime=float(Path('/proc/uptime').read_text().split()[0]),
                  cores=sum(row.split(' ', 1)[0][3:].isdigit() for row in rows if row.startswith('cpu')),
                  cpu_total=sum(cpu), cpu_idle=sum(cpu[3:5]), load=load,
                  memory_total=memory['MemTotal'], memory_available=memory.get('MemAvailable', 0),
                  memory_known='MemAvailable' in memory)
    try:
        disk = os.statvfs('/')
        result.update(space_known=disk.f_blocks > 0, space_total=disk.f_blocks * disk.f_frsize,
                      space_used=(disk.f_blocks - disk.f_bfree) * disk.f_frsize)
    except OSError:
        pass
    try:
        net = {name.strip(): [int(value) for value in fields.split()]
               for line in Path('/proc/net/dev').read_text().splitlines()[2:]
               for name, _, fields in [line.partition(':')] if name.strip() != 'lo'}
        result.update(net_known=True, net_devices=sorted(net)[:128],
                      net_read=sum(values[0] for values in net.values()),
                      net_write=sum(values[8] for values in net.values()))
    except OSError:
        pass
    try:
        # Count whole backing devices, excluding partitions and stacked devices.
        disks = {}
        for line in Path('/proc/diskstats').read_text().splitlines():
            values = line.split()
            name = values[2]
            device = Path('/sys/block') / name
            if (len(values) >= 14 and not name.startswith(('loop', 'ram', 'zram'))
                    and device.is_dir() and not any((device / 'slaves').iterdir())):
                disks[name] = [int(value) for value in values[3:]]
        result.update(io_known=bool(disks), io_devices=sorted(disks)[:128],
                      io_read=sum(values[2] for values in disks.values()) * 512,
                      io_write=sum(values[6] for values in disks.values()) * 512,
                      io_operations=sum(values[0] + values[4] for values in disks.values()),
                      io_millis=sum(values[3] + values[7] for values in disks.values()))
    except OSError:
        pass
    return result


if __name__ == '__main__':
    try:
        print(json.dumps(sample(), allow_nan=False))
    except (OSError, ValueError, KeyError, IndexError):
        raise SystemExit(1)
