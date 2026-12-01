<?php

declare(strict_types=1);

require_once __DIR__ . '/../autoload.php';

use VHttpd\Wire\WorkerHttpBinaryCodec;

[$requestHex, $responseHex] = file(dirname(__DIR__, 3) . '/tests/fixtures/worker-http-binary-v2.hex', FILE_IGNORE_NEW_LINES);
$request = hex2bin($requestHex);
$body = "A\0\xffZ";
$expected = [
    'keep_alive' => true,
    'id' => 'trace', 'method' => 'POST', 'path' => '/binary', 'scheme' => 'https',
    'host' => 'example.test', 'port' => '443', 'protocol_version' => '1.1', 'remote_addr' => '127.0.0.1',
    'query' => ['q' => 'a'], 'headers' => ['x-request-id' => 'req'], 'cookies' => ['cookie' => 'v'],
    'attributes' => ['key' => 'value'], 'server' => ['method' => 'POST'], 'uploaded_files' => ['upload.bin'],
    'body' => $body,
];
if (WorkerHttpBinaryCodec::decodeRequest($request) !== $expected) {
    throw new RuntimeException('PHP did not decode the V HTTP request fixture');
}
$response = WorkerHttpBinaryCodec::encodeResponse([
    'id' => 'trace', 'status' => 201, 'headers' => ['content-type' => 'application/octet-stream'], 'body' => $body, 'keep_alive' => true,
]);
if (bin2hex($response) !== $responseHex) {
    throw new RuntimeException('PHP binary response diverges from the V fixture');
}
if (WorkerHttpBinaryCodec::matches("VHW\x01" . substr($request, 5))) {
    throw new RuntimeException('retired binary version accepted');
}
for ($size = 4; $size < strlen($request) - strlen($body); ++$size) {
    try {
        WorkerHttpBinaryCodec::decodeRequest(substr($request, 0, $size));
    } catch (RuntimeException) {
        continue;
    }
    throw new RuntimeException("request accepted truncated metadata at {$size}");
}

echo "ok\n";
