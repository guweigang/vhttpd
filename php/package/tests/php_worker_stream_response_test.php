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

return static function (array $request): StreamResponse|array {
    if ($request['path'] === '/error') {
        throw new RuntimeException('worker exception');
    }
    if ($request['path'] !== '/download') {
        $body = array_key_exists('keep_alive', $request) ? 'unexpected transport field' : $request['path'];
        return ['body' => $body . ($request['body'] ?? '')];
    }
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
    $legacy = connectWorker($socket);
    FrameCodec::write($legacy, '{"id":"legacy","method":"GET","path":"/legacy"}');
    $legacyResponse = json_decode(FrameCodec::read($legacy), true, 512, JSON_THROW_ON_ERROR);
    assertSame('/legacy', $legacyResponse['body'], 'legacy body');
    assertSame(null, $legacyResponse['keep_alive'] ?? null, 'legacy capability');
    assertWorkerClosed($legacy, 'legacy connection hung open');

    $conn = connectWorker($socket);
    foreach (['/first', '/second'] as $path) {
        FrameCodec::write($conn, json_encode(['id' => $path, 'method' => 'GET', 'path' => $path, 'keep_alive' => true], JSON_THROW_ON_ERROR));
        $response = json_decode(FrameCodec::read($conn), true, 512, JSON_THROW_ON_ERROR);
        assertSame($path, $response['body'], 'JSON response on pooled connection');
        assertSame(true, $response['keep_alive'], 'JSON reuse acknowledged');
    }
    FrameCodec::write($conn, '{"id":"stream-1","method":"GET","path":"/download","keep_alive":true}');
    assertStreamResponse($conn);

    $conn = connectWorker($socket);
    FrameCodec::write($conn, binaryRequest('/download', keepAlive: false));
    assertStreamResponse($conn);

    $conn = connectWorker($socket);
    FrameCodec::write($conn, binaryRequest('/one-shot', keepAlive: false));
    $oneShot = FrameCodec::read($conn);
    assertSame("VHW\x02\x00", substr($oneShot, 0, 5), 'one-shot avoids reuse');
    assertWorkerClosed($conn, 'one-shot connection hung open');

    $conn = connectWorker($socket);
    $body = "A\0\xffZ";
    foreach (['/first', '/second'] as $path) {
        FrameCodec::write($conn, binaryRequest($path, $body));
        $response = FrameCodec::read($conn);
        assertSame("VHW\x02\x01", substr($response, 0, 5), 'binary reuse acknowledged');
        assertSame($path . $body, substr($response, -strlen($path . $body)), 'binary body on pooled connection');
    }
    FrameCodec::write($conn, binaryRequest('/download'));
    assertStreamResponse($conn);

    $conn = connectWorker($socket);
    FrameCodec::write($conn, binaryRequest('/error'));
    $response = FrameCodec::read($conn);
    assertSame("VHW\x02\x00", substr($response, 0, 5), 'binary error declines reuse');
    assertSame(500, unpack('N', $response, 5)[1], 'binary error status');
    assertWorkerClosed($conn, 'error connection hung open');
} finally {
    posix_kill($pid, SIGTERM);
    pcntl_waitpid($pid, $status);
    @unlink($socket);
    @unlink($appFile);
}

echo "ok\n";

function binaryRequest(string $path, string $body = '', bool $keepAlive = true): string
{
    $frame = "VHW\x02" . ($keepAlive ? "\x01" : "\x00");
    foreach (['request-id', 'POST', $path, 'http', 'localhost', '', '1.1', ''] as $value) {
        $frame .= pack('N', strlen($value)) . $value;
    }
    // Five empty maps and an empty upload list.
    return $frame . str_repeat("\0", 24) . $body;
}

function assertWorkerClosed($conn, string $label): void
{
    fread($conn, 1);
    $closed = feof($conn);
    fclose($conn);
    assertSame(true, $closed, $label);
}

function assertStreamResponse($conn): void
{
    $start = json_decode(FrameCodec::read($conn), true, 512, JSON_THROW_ON_ERROR);
    $chunk1 = json_decode(FrameCodec::read($conn), true, 512, JSON_THROW_ON_ERROR);
    $chunk2 = json_decode(FrameCodec::read($conn), true, 512, JSON_THROW_ON_ERROR);
    $end = json_decode(FrameCodec::read($conn), true, 512, JSON_THROW_ON_ERROR);
    assertWorkerClosed($conn, 'stream connection hung open');

    assertSame(null, $start['keep_alive'] ?? null, 'stream capability');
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

function connectWorker(string $socket)
{
    $conn = @stream_socket_client('unix://' . $socket, $errno, $errstr, 1.0);
    if (!is_resource($conn)) {
        throw new RuntimeException("connect failed: {$errstr} ({$errno})");
    }
    stream_set_timeout($conn, 1);
    return $conn;
}

function assertSame(mixed $expected, mixed $actual, string $label): void
{
    if ($expected !== $actual) {
        throw new RuntimeException($label . "\nexpected: " . var_export($expected, true)
            . "\nactual: " . var_export($actual, true));
    }
}
