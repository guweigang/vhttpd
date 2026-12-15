"""Exercise one full-duplex TCP flow through two userspace tailscaled instances."""
import os
import select
import subprocess
import sys
import time
from contextlib import ExitStack

source, destination, address, port, seconds = sys.argv[1:]
duration = int(seconds)
block = 32768


def start(stack, node, *command):
    process = subprocess.Popen(['docker', 'exec', '-i', node, *command],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    stack.enter_context(process)
    stack.callback(process.kill)
    os.set_blocking(process.stdin.fileno(), False)
    return process


def transfer(sender, receiver):
    expected = os.urandom(block)
    deadline = time.monotonic() + 8
    sent = 0
    received = bytearray()
    while len(received) < block:
        writers = [sender.stdin] if sent < block else []
        readers, ready, _ = select.select([receiver.stdout], writers, [], max(0, deadline - time.monotonic()))
        if not readers and not ready:
            raise TimeoutError(f'TCP stalled after {len(received)} bytes')
        if ready:
            sent += os.write(sender.stdin.fileno(), expected[sent:])
        if readers:
            data = os.read(receiver.stdout.fileno(), block - len(received))
            if not data:
                raise EOFError(f'TCP closed after {len(received)} bytes')
            received.extend(data)
    if expected != received:
        raise ValueError('TCP payload mismatch')


with ExitStack() as stack:
    server = start(stack, destination, 'nc', '-l', '-p', port)
    time.sleep(.5)
    client = start(stack, source, 'tailscale', 'nc', address, port)
    start_time = time.monotonic()
    rounds = 0
    worst = 0
    while True:
        tick = time.monotonic()
        transfer(client, server)
        transfer(server, client)
        rounds += 1
        worst = max(worst, time.monotonic() - tick)
        elapsed = time.monotonic() - start_time
        if rounds % 30 == 0 or elapsed >= duration:
            print(f'TCP {elapsed:.1f}s, {rounds} exchanges, {rounds * block} verified bytes each way, '
                  f'slowest exchange {worst:.3f}s', flush=True)
        if elapsed >= duration:
            break
        time.sleep(max(0, tick + 1 - time.monotonic()))
