<?php

declare(strict_types=1);

namespace VHttpd\Wire;

/** Binary buffered HTTP payloads inside the existing Worker length prefix. */
final class WorkerHttpBinaryCodec
{
    private const MAGIC = "VHW\x02";
    private const MAX_FRAME_SIZE = 16 * 1024 * 1024;

    public static function matches(string $frame): bool
    {
        return str_starts_with($frame, self::MAGIC);
    }

    /** @return array<string,mixed> */
    public static function decodeRequest(string $frame): array
    {
        if (!self::matches($frame)) {
            throw new \RuntimeException('invalid binary HTTP worker request version');
        }
        $offset = strlen(self::MAGIC);
        if (!isset($frame[$offset]) || ($frame[$offset] !== "\x00" && $frame[$offset] !== "\x01")) {
            throw new \RuntimeException('invalid binary HTTP worker request flags');
        }
        $request = ['keep_alive' => $frame[$offset++] === "\x01"];
        foreach (['id', 'method', 'path', 'scheme', 'host', 'port', 'protocol_version', 'remote_addr'] as $key) {
            $request[$key] = self::readString($frame, $offset);
        }
        foreach (['query', 'headers', 'cookies', 'attributes', 'server'] as $key) {
            $request[$key] = self::readMap($frame, $offset);
        }
        $count = self::readU32($frame, $offset);
        if ($count > intdiv(strlen($frame) - $offset, 4)) {
            throw new \RuntimeException('invalid binary HTTP worker upload count');
        }
        $uploads = [];
        for ($i = 0; $i < $count; ++$i) {
            $uploads[] = self::readString($frame, $offset);
        }
        $request['uploaded_files'] = $uploads;
        $request['body'] = substr($frame, $offset);
        return $request;
    }

    /** @param array{id:string,status:int,headers:array<string,string>,body:string,keep_alive?:bool} $response */
    public static function encodeResponse(array $response): string
    {
        $id = $response['id'];
        $headers = $response['headers'];
        $body = $response['body'];
        $flags = ($response['keep_alive'] ?? false) ? "\x01" : "\x00";
        $frame = self::MAGIC . $flags . pack('NN', $response['status'], strlen($id)) . $id . pack('N', count($headers));
        foreach ($headers as $name => $value) {
            $name = (string) $name;
            $frame .= pack('N', strlen($name)) . $name . pack('N', strlen($value)) . $value;
        }
        if (strlen($frame) + strlen($body) > self::MAX_FRAME_SIZE) {
            throw new \RuntimeException('binary HTTP worker response exceeds frame limit');
        }
        return $frame . $body;
    }

    private static function readU32(string $frame, int &$offset): int
    {
        if (strlen($frame) - $offset < 4) {
            throw new \RuntimeException('truncated binary HTTP worker integer');
        }
        $value = unpack('Nvalue', $frame, $offset)['value'];
        if ($value < 0) {
            throw new \RuntimeException('invalid binary HTTP worker length');
        }
        $offset += 4;
        return $value;
    }

    private static function readString(string $frame, int &$offset): string
    {
        $size = self::readU32($frame, $offset);
        if ($size > strlen($frame) - $offset) {
            throw new \RuntimeException('truncated binary HTTP worker string');
        }
        $value = substr($frame, $offset, $size);
        $offset += $size;
        return $value;
    }

    /** @return array<string,string> */
    private static function readMap(string $frame, int &$offset): array
    {
        $count = self::readU32($frame, $offset);
        if ($count > intdiv(strlen($frame) - $offset, 8)) {
            throw new \RuntimeException('invalid binary HTTP worker map count');
        }
        $values = [];
        for ($i = 0; $i < $count; ++$i) {
            $key = self::readString($frame, $offset);
            $values[$key] = self::readString($frame, $offset);
        }
        return $values;
    }
}
