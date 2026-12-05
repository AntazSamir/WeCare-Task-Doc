/**
 * WeCare PMS — Authenticated Backup Encryption Utility (AES-256-GCM)
 *
 * Envelope format ("WCBK02", 90-byte authenticated header + ciphertext):
 *   Bytes  0..5   : Magic "WCBK02" (6 bytes)
 *   Bytes  6..21  : Scrypt salt (16 bytes)
 *   Bytes 22..33  : AES-GCM random IV (12 bytes)
 *   Bytes 34..49  : AES-GCM 128-bit auth tag (16 bytes)
 *   Bytes 50..57  : Plaintext byte length UInt64BE (8 bytes)
 *   Bytes 58..89  : Plaintext SHA-256 digest (32 bytes)
 *   Bytes 90..end : AES-256-GCM ciphertext
 *
 * AAD = "WCBK02|" + plaintextSize + "|" + plaintextSha256Hex
 * Both GCM auth-tag verification AND post-decryption SHA-256 equality check
 * must succeed; any bit-flip in header or ciphertext fails loudly.
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

export const BACKUP_MAGIC = Buffer.from('WCBK02', 'ascii');
const SALT_LEN = 16;
const IV_LEN = 12;
const TAG_LEN = 16;
const SIZE_LEN = 8;
const SHA_LEN = 32;
const HEADER_LEN = BACKUP_MAGIC.length + SALT_LEN + IV_LEN + TAG_LEN + SIZE_LEN + SHA_LEN; // 90 bytes

// 256 MB hard upper bound for buffered crypto in 512 MB free-tier containers
export const MAX_IN_MEMORY_BACKUP_BYTES = 256 * 1024 * 1024;

const SCRYPT_PARAMS = { N: 16384, r: 8, p: 1, maxmem: 64 * 1024 * 1024 };

export function resolveDefaultKeyFile(): string {
  if (process.env.WECARE_BACKUP_KEY_FILE?.trim()) {
    return process.env.WECARE_BACKUP_KEY_FILE.trim();
  }
  const homeDir = os.homedir() || process.env.HOME || '/tmp';
  return path.join(homeDir, '.wecare-pms-backups', '.backup.key');
}

function assertSafeBufferSize(byteLength: number, maxBytes: number, context: string) {
  if (!Number.isSafeInteger(maxBytes) || maxBytes <= 0) {
    throw new Error(`Invalid maxBytes limit (${maxBytes}) for ${context}.`);
  }
  if (byteLength > maxBytes) {
    throw new Error(
      `Backup payload exceeds in-memory safety limit for ${context} (${byteLength} bytes > ${maxBytes} bytes).`
    );
  }
}

function assertInputFileWithinLimit(inputPath: string, maxBytes: number, context: string) {
  const st = fs.statSync(inputPath);
  if (!st.isFile()) {
    throw new Error(`Expected regular file at "${inputPath}" for ${context}.`);
  }
  assertSafeBufferSize(st.size, maxBytes, context);
}

function deriveKey(passphrase: string, salt: Buffer): Buffer {
  if (!passphrase || passphrase.length < 16) {
    throw new Error('Backup passphrase/key must be at least 16 characters.');
  }
  return crypto.scryptSync(passphrase, salt, 32, SCRYPT_PARAMS);
}

function buildAad(plaintextLen: number, sha256Digest: Buffer): Buffer {
  return Buffer.from(`WCBK02|${plaintextLen}|${sha256Digest.toString('hex')}`, 'ascii');
}

export function encryptBufferGCM(
  plaintext: Buffer,
  passphrase: string,
  maxBytes: number = MAX_IN_MEMORY_BACKUP_BYTES
): Buffer {
  assertSafeBufferSize(plaintext.length, maxBytes, 'encryptBufferGCM');
  const salt = crypto.randomBytes(SALT_LEN);
  const iv = crypto.randomBytes(IV_LEN);
  const key = deriveKey(passphrase, salt);
  try {
    const sha256Digest = crypto.createHash('sha256').update(plaintext).digest();
    const sizeBuf = Buffer.alloc(SIZE_LEN);
    sizeBuf.writeBigUInt64BE(BigInt(plaintext.length), 0);

    const aad = buildAad(plaintext.length, sha256Digest);
    const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
    cipher.setAAD(aad);

    const encrypted = Buffer.concat([cipher.update(plaintext), cipher.final()]);
    const authTag = cipher.getAuthTag();

    return Buffer.concat([BACKUP_MAGIC, salt, iv, authTag, sizeBuf, sha256Digest, encrypted]);
  } finally {
    key.fill(0);
  }
}

export function decryptBufferGCM(
  envelope: Buffer,
  passphrase: string,
  maxBytes: number = MAX_IN_MEMORY_BACKUP_BYTES
): { plaintext: Buffer; sha256Hex: string; sizeBytes: number } {
  if (envelope.length < HEADER_LEN) {
    throw new Error(`Invalid encrypted backup: too short (${envelope.length} < ${HEADER_LEN} bytes).`);
  }
  assertSafeBufferSize(envelope.length - HEADER_LEN, maxBytes, 'decryptBufferGCM(envelope)');

  let offset = 0;
  const magic = envelope.subarray(offset, offset + BACKUP_MAGIC.length);
  offset += BACKUP_MAGIC.length;
  if (!crypto.timingSafeEqual(magic, BACKUP_MAGIC)) {
    throw new Error('Invalid encrypted backup magic header (expected WCBK02 AES-256-GCM).');
  }

  const salt = envelope.subarray(offset, offset + SALT_LEN);
  offset += SALT_LEN;
  const iv = envelope.subarray(offset, offset + IV_LEN);
  offset += IV_LEN;
  const authTag = envelope.subarray(offset, offset + TAG_LEN);
  offset += TAG_LEN;
  const sizeBig = envelope.subarray(offset, offset + SIZE_LEN).readBigUInt64BE(0);
  offset += SIZE_LEN;
  const expectedSha = envelope.subarray(offset, offset + SHA_LEN);
  offset += SHA_LEN;
  const ciphertext = envelope.subarray(offset);

  const expectedSize = Number(sizeBig);
  if (!Number.isSafeInteger(expectedSize) || expectedSize < 0) {
    throw new Error('Corrupt encrypted backup size metadata.');
  }
  assertSafeBufferSize(expectedSize, maxBytes, 'decryptBufferGCM(plaintext)');

  const key = deriveKey(passphrase, salt);
  let plaintext: Buffer | null = null;
  try {
    const decipher = crypto.createDecipheriv('aes-256-gcm', key, iv);
    decipher.setAuthTag(authTag);
    decipher.setAAD(buildAad(expectedSize, expectedSha));

    plaintext = Buffer.concat([decipher.update(ciphertext), decipher.final()]);
    if (plaintext.length !== expectedSize) {
      throw new Error(`Decrypted byte size mismatch: got ${plaintext.length}, expected ${expectedSize}.`);
    }

    const actualSha = crypto.createHash('sha256').update(plaintext).digest();
    if (!crypto.timingSafeEqual(actualSha, expectedSha)) {
      throw new Error('Decrypted SHA-256 integrity digest mismatch.');
    }

    const out = plaintext;
    plaintext = null; // Ownership transferred to caller
    return {
      plaintext: out,
      sha256Hex: actualSha.toString('hex'),
      sizeBytes: out.length,
    };
  } finally {
    key.fill(0);
    if (plaintext) {
      plaintext.fill(0);
    }
  }
}

export function encryptFileGCM(
  inputPath: string,
  outputPath: string,
  passphrase: string,
  maxBytes: number = MAX_IN_MEMORY_BACKUP_BYTES
) {
  assertInputFileWithinLimit(inputPath, maxBytes, 'encryptFileGCM');
  const plaintext = fs.readFileSync(inputPath);
  let envelope: Buffer | null = null;
  try {
    const sha256Hex = crypto.createHash('sha256').update(plaintext).digest('hex');
    envelope = encryptBufferGCM(plaintext, passphrase, maxBytes);
    fs.mkdirSync(path.dirname(outputPath), { recursive: true, mode: 0o700 });
    fs.writeFileSync(outputPath, envelope, { mode: 0o600 });
    return { plaintextBytes: plaintext.length, encryptedBytes: envelope.length, sha256Hex };
  } finally {
    plaintext.fill(0);
    if (envelope) envelope.fill(0);
  }
}

export function decryptFileGCM(
  inputPath: string,
  outputPath: string,
  passphrase: string,
  maxBytes: number = MAX_IN_MEMORY_BACKUP_BYTES
) {
  assertInputFileWithinLimit(inputPath, maxBytes + HEADER_LEN, 'decryptFileGCM');
  const envelope = fs.readFileSync(inputPath);
  let plaintext: Buffer | null = null;
  try {
    const res = decryptBufferGCM(envelope, passphrase, maxBytes);
    plaintext = res.plaintext;
    fs.mkdirSync(path.dirname(outputPath), { recursive: true, mode: 0o700 });
    fs.writeFileSync(outputPath, plaintext, { mode: 0o600 });
    return { sizeBytes: res.sizeBytes, sha256Hex: res.sha256Hex };
  } finally {
    envelope.fill(0);
    if (plaintext) plaintext.fill(0);
  }
}

export function verifyEncryptedFileGCM(
  inputPath: string,
  passphrase: string,
  maxBytes: number = MAX_IN_MEMORY_BACKUP_BYTES
) {
  assertInputFileWithinLimit(inputPath, maxBytes + HEADER_LEN, 'verifyEncryptedFileGCM');
  const envelope = fs.readFileSync(inputPath);
  let plaintext: Buffer | null = null;
  try {
    const res = decryptBufferGCM(envelope, passphrase, maxBytes);
    plaintext = res.plaintext;
    return { valid: true, sizeBytes: res.sizeBytes, sha256Hex: res.sha256Hex };
  } finally {
    envelope.fill(0);
    if (plaintext) plaintext.fill(0);
  }
}

export function loadPassphrase(keyFileArg?: string): string {
  if (keyFileArg) {
    const st = fs.existsSync(keyFileArg) ? fs.statSync(keyFileArg) : null;
    if (!st || !st.isFile()) {
      throw new Error(`Provided --key-file "${keyFileArg}" does not exist or is not a regular file.`);
    }
    return fs.readFileSync(keyFileArg, 'utf8').trim();
  }
  if (process.env.WECARE_BACKUP_KEY) {
    return process.env.WECARE_BACKUP_KEY.trim();
  }
  const candidate = resolveDefaultKeyFile();
  if (fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
    return fs.readFileSync(candidate, 'utf8').trim();
  }
  throw new Error(
    `Missing passphrase: pass --key-file <path>, set WECARE_BACKUP_KEY, set WECARE_BACKUP_KEY_FILE, or create "${candidate}".`
  );
}

function parseArgs(argv: string[]) {
  const opts: Record<string, string> = {};
  const positional: string[] = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith('--') && i + 1 < argv.length) {
      opts[a.slice(2)] = argv[++i];
    } else {
      positional.push(a);
    }
  }
  return { cmd: positional[0], opts };
}

// Direct CLI execution when run via `tsx scripts/backup_crypto.ts ...`
const invokedDirectly =
  typeof process !== 'undefined' &&
  Array.isArray(process.argv) &&
  process.argv[1] &&
  path.basename(process.argv[1]).startsWith('backup_crypto');

if (invokedDirectly) {
  const { cmd, opts } = parseArgs(process.argv.slice(2));
  try {
    const key = loadPassphrase(opts['key-file']);
    if (cmd === 'encrypt' && opts.in && opts.out) {
      const info = encryptFileGCM(opts.in, opts.out, key);
      console.log(JSON.stringify({ ok: true, mode: 'encrypt-gcm', ...info }));
    } else if (cmd === 'decrypt' && opts.in && opts.out) {
      const info = decryptFileGCM(opts.in, opts.out, key);
      console.log(JSON.stringify({ ok: true, mode: 'decrypt-gcm', ...info }));
    } else if (cmd === 'verify' && opts.in) {
      const info = verifyEncryptedFileGCM(opts.in, key);
      console.log(JSON.stringify({ ok: true, mode: 'verify-gcm', ...info }));
    } else if (cmd === 'upgrade-cbc' && opts.in && opts.out) {
      assertInputFileWithinLimit(opts.in, MAX_IN_MEMORY_BACKUP_BYTES, 'upgrade-cbc');
      // Decrypt legacy Phase 0 OpenSSL AES-256-CBC into memory via stdout & re-encrypt as GCM
      const plaintext = execFileSync(
        'openssl',
        ['enc', '-d', '-aes-256-cbc', '-pbkdf2', '-iter', '600000', '-pass', 'env:WECARE_OPENSSL_PASS', '-in', opts.in],
        { env: { ...process.env, WECARE_OPENSSL_PASS: key }, maxBuffer: MAX_IN_MEMORY_BACKUP_BYTES }
      );
      let envelope: Buffer | null = null;
      try {
        const sha256Hex = crypto.createHash('sha256').update(plaintext).digest('hex');
        envelope = encryptBufferGCM(plaintext, key);
        fs.mkdirSync(path.dirname(opts.out), { recursive: true, mode: 0o700 });
        fs.writeFileSync(opts.out, envelope, { mode: 0o600 });
        console.log(JSON.stringify({ ok: true, mode: 'upgrade-cbc-to-gcm', encryptedBytes: envelope.length, sha256Hex }));
      } finally {
        plaintext.fill(0);
        if (envelope) envelope.fill(0);
      }
    } else {
      console.error('Usage: backup_crypto.ts <encrypt|decrypt|verify|upgrade-cbc> --in <file> [--out <file>] [--key-file <file>]');
      process.exit(2);
    }
  } catch (err: any) {
    console.error(JSON.stringify({ ok: false, error: err?.message || String(err) }));
    process.exit(1);
  }
}
