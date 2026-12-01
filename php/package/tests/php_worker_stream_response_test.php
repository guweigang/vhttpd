<?php

declare(strict_types=1);

require_once __DIR__ . '/../autoload.php';

use VHttpd\PhpWorker\Server;
use VHttpd\Wire\FrameCodec;

if (!function_exists('pcntl_fork') || !extension_loaded('sockets')) {
    fwrite(STDERR, "skip: pcntl and sockets extensions are required\n");
    exit(0);
}

$socket = '/tmp/vhttpd-php-worker-stream-' . getmypid() . '.sock';
$appFile = '/tmp/vhttpd-php-worker-stream-app-' . getmypid() . '.php';
@unlink($socket);

file_put_contents($appFile, <<<'PHP'
<?php
use VHttpd\PhpWorker\StreamResponse;

return static function (array $request): StreamResponse {
    return StreamResponse::text((static function (): iterable {
        yield "he";
        yield "llo";
    })(), 200, 'text/plain; charset=utf-8', ['x-test' => 'stream']);
};
PHP);

$pid = pcntl_fork();
if ($pid === -1) {
    fwrite(STDERR, "failed to fork\n");
    exit(1);
}

if ($pid === 0) {
    try {
        (new Server($socket, $appFile))->run();
    } catch (Throwable $e) {
        fwrite(STDERR, $e->getMessage() . "\n");
        exit(1);
    }
    exit(0);
}

for ($i = 0; $i < 100 && !file_exists($socket); ++$i) {
    usleep(20_000);
}

try {
    $request = json_encode([
        'id' => 'stream-1',
        'method' => 'GET',
        'path' => '/download',
    ], JSON_THROW_ON_ERROR);
    $fixture = file(dirname(__DIR__, 3) . '/tests/fixtures/worker-http-binary-v1.hex', FILE_IGNORE_NEW_LINES);
    foreach ([$request, hex2bin($fixture[0])] as $payload) {
        $conn = stream_socket_client('unix://' . $socket, $errno, $errstr, 1.0);
        if (!is_resource($conn)) {
            throw new RuntimeException("connect failed: {$errstr} ({$errno})");
        }
        try {
            FrameCodec::write($conn, $payload);
            $start = json_decode(FrameCodec::read($conn), true, 512, JSON_THROW_ON_ERROR);
            $chunk1 = json_decode(FrameCodec::read($conn), true, 512, JSON_THROW_ON_ERROR);
            $chunk2 = json_decode(FrameCodec::read($conn), true, 512, JSON_THROW_ON_ERROR);
            $end = json_decode(FrameCodec::read($conn), true, 512, JSON_THROW_ON_ERROR);
        } finally {
            fclose($conn);
        }

        assertSame('stream', $start['mode'] ?? null, 'start mode');
        assertSame('start', $start['event'] ?? null, 'start event');
        assertSame(200, $start['status'] ?? null, 'start status');
        assertSame('text', $start['stream_type'] ?? null, 'start stream_type');
        assertSame('stream', $start['headers']['x-test'] ?? null, 'start header');
        assertSame('chunk', $chunk1['event'] ?? null, 'chunk1 event');
        assertSame(base64_encode('he'), $chunk1['data_base64'] ?? null, 'chunk1 data');
        assertSame('chunk', $chunk2['event'] ?? null, 'chunk2 event');
        assertSame(base64_encode('llo'), $chunk2['data_base64'] ?? null, 'chunk2 data');
        assertSame('end', $end['event'] ?? null, 'end event');
    }
} finally {
    posix_kill($pid, SIGTERM);
    pcntl_waitpid($pid, $status);
    @unlink($socket);
    @unlink($appFile);
}

echo "ok\n";

function assertSame(mixed $expected, mixed $actual, string $label): void
{
    if ($expected !== $actual) {
        throw new RuntimeException($label . "\nexpected: " . var_export($expected, true)
            . "\nactual: " . var_export($actual, true));
    }
}
