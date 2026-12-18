#!/usr/bin/env node
// HMENC1 容器工具（2026-12-18 壳加密加固 A 档）。
// 格式与 lib/security/hardening.dart / HardeningPlugin.kt 一字不差：
//   magic "HMENC1\0\0"(8) + ver(1) + keyId(8) + nonce(12)
//   + AES-256-GCM 密文 + tag(16)，purpose 进 AAD。
// 主密钥不入仓：优先 env HM_HARDENING_KEY_B64（CI secret），
// 否则读签名备份目录 hardening/hardening-key.bin（600 权限，
// HM_HARDENING_KEY_FILE 可覆盖路径）。密钥值永不打印。
//
// 用法：
//   node scripts/hardening/hmenc.mjs encrypt <in> <out> <purpose>
//   node scripts/hardening/hmenc.mjs decrypt <in> <out> <purpose>
//   node scripts/hardening/hmenc.mjs encrypt-assets [--remove-plain] [--root <dir>]
//   node scripts/hardening/hmenc.mjs obf <seed> <明文>   # 字符串编码
//   node scripts/hardening/hmenc.mjs key-id               # 只打 keyId
import {
  createCipheriv, createDecipheriv, createHash, randomBytes,
} from 'node:crypto';
import {
  existsSync, readFileSync, rmSync, statSync, writeFileSync,
} from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

const MAGIC = Buffer.from([0x48, 0x4d, 0x45, 0x4e, 0x43, 0x31, 0, 0]);

// 与 HardeningAssets.encryptedAssetPaths 一字不差。
export const ASSET_TARGETS = [
  'assets/site_library/roster.json',
  'assets/site_library/site_library.sql.gz',
  'assets/haikuo_builtin_rules.json',
  'assets/builtin_sites/modules.json',
  'assets/builtin_sites/film_sites_moved.json',
  'assets/unified_video_categories.json',
  'assets/jars/zakatv.jar',
  'assets/jars/youtube.jar',
  'assets/jars/one.jar',
  'assets/config/config.json',
  'assets/config/filter.json',
  'assets/detect/rules.json',
  'assets/onekey_templates.json',
];

export function loadKey() {
  const b64 = process.env.HM_HARDENING_KEY_B64;
  if (b64) {
    const key = Buffer.from(b64.trim(), 'base64');
    if (key.length !== 32) {
      console.error('HM_HARDENING_KEY_B64 解出不是 32 字节，拒绝继续');
      process.exit(1);
    }
    return key;
  }
  const path = (process.env.HM_HARDENING_KEY_FILE ||
    '~/workspace/hongmeng/signing_backup_wanyuan_20261210/hardening/hardening-key.bin')
    .replace(/^~\//, `${homedir()}/`);
  if (!existsSync(path)) {
    console.error(`主密钥不在 ${path}，也不在 HM_HARDENING_KEY_B64。` +
      '密钥只存签名备份目录（600），不入仓；缺钥拒绝加密，' +
      '不许拿假钥加密出打不开的包。');
    process.exit(1);
  }
  const key = readFileSync(path);
  if (key.length !== 32) {
    console.error('主密钥文件不是 32 字节，拒绝继续');
    process.exit(1);
  }
  return key;
}

export function keyIdOf(key) {
  return createHash('sha256').update(key).digest().subarray(0, 8);
}

export function encryptContainer(plain, purpose, key) {
  const nonce = randomBytes(12);
  const cipher = createCipheriv('aes-256-gcm', key, nonce);
  cipher.setAAD(Buffer.from(purpose, 'utf8'));
  const ct = Buffer.concat([cipher.update(plain), cipher.final()]);
  const tag = cipher.getAuthTag();
  return Buffer.concat([
    MAGIC, Buffer.from([1]), keyIdOf(key), nonce, ct, tag,
  ]);
}

export function decryptContainer(bytes, purpose, key) {
  if (bytes.length < 45 || !bytes.subarray(0, 8).equals(MAGIC) ||
      bytes[8] !== 1) {
    throw new Error('不是 HMENC1 容器');
  }
  const nonce = bytes.subarray(17, 29);
  const tag = bytes.subarray(bytes.length - 16);
  const ct = bytes.subarray(29, bytes.length - 16);
  const decipher = createDecipheriv('aes-256-gcm', key, nonce);
  decipher.setAAD(Buffer.from(purpose, 'utf8'));
  decipher.setAuthTag(tag);
  return Buffer.concat([decipher.update(ct), decipher.final()]);
}

function obf(seed, plain) {
  const data = Buffer.from(plain, 'utf8');
  const out = Buffer.alloc(data.length);
  let offset = 0;
  let counter = 0;
  while (offset < data.length) {
    const ctr = Buffer.alloc(4);
    ctr.writeUInt32LE(counter);
    const block = createHash('sha256')
      .update(Buffer.concat([Buffer.from(seed, 'utf8'), ctr])).digest();
    for (let i = 0; i < block.length && offset < data.length; i++) {
      out[offset] = data[offset] ^ block[i];
      offset++;
    }
    counter++;
  }
  return out.toString('base64');
}

function main() {
  const [cmd, ...args] = process.argv.slice(2);
  if (cmd === 'obf') {
    const [seed, plain] = args;
    if (!seed || plain === undefined) {
      console.error('用法: hmenc.mjs obf <seed> <明文>');
      process.exit(1);
    }
    console.log(obf(seed, plain));
    return;
  }
  const key = loadKey();
  if (cmd === 'key-id') {
    console.log(keyIdOf(key).toString('hex'));
    return;
  }
  if (cmd === 'encrypt' || cmd === 'decrypt') {
    const [input, output, purpose] = args;
    if (!input || !output || !purpose) {
      console.error(`用法: hmenc.mjs ${cmd} <in> <out> <purpose>`);
      process.exit(1);
    }
    const data = readFileSync(input);
    const result = cmd === 'encrypt'
      ? encryptContainer(data, purpose, key)
      : decryptContainer(data, purpose, key);
    writeFileSync(output, result);
    console.log(`${cmd} ${input} -> ${output} (${data.length} -> ${result.length} B)`);
    return;
  }
  if (cmd === 'encrypt-assets') {
    const removePlain = args.includes('--remove-plain');
    const rootIdx = args.indexOf('--root');
    const root = rootIdx >= 0 ? args[rootIdx + 1] : process.cwd();
    let done = 0;
    let skipped = 0;
    for (const rel of ASSET_TARGETS) {
      const plainPath = join(root, rel);
      if (!existsSync(plainPath)) {
        console.log(`跳过（不存在）: ${rel}`);
        skipped++;
        continue;
      }
      const plain = readFileSync(plainPath);
      const enc = encryptContainer(plain, rel, key);
      // 自验：解回逐字节一致才落盘，加密脚本出错不许进包。
      const back = decryptContainer(enc, rel, key);
      if (!back.equals(plain)) {
        console.error(`自验失败，拒绝落盘: ${rel}`);
        process.exit(1);
      }
      writeFileSync(`${plainPath}.hmenc`, enc);
      done++;
      console.log(`加密 ${rel}: ${plain.length} -> ${enc.length} B`);
      if (removePlain) {
        rmSync(plainPath);
        console.log(`  已删明文（构建 staging）: ${rel}`);
      }
    }
    if (removePlain) {
      // 单文件列名的资产（jars/config 等）pubspec 条目同步换成
      // .hmenc，否则 flutter 打包找不到明文直接失败；目录列名
      // （site_library/ 等）自动带 .hmenc，不用改。
      const pubspecPath = join(root, 'pubspec.yaml');
      if (existsSync(pubspecPath)) {
        let pub = readFileSync(pubspecPath, 'utf8');
        for (const rel of ASSET_TARGETS) {
          pub = pub.replaceAll(`- ${rel}\n`, `- ${rel}.hmenc\n`);
        }
        writeFileSync(pubspecPath, pub);
        console.log('pubspec.yaml 资产条目已换 .hmenc（staging）');
      }
    }
    console.log(`资产加密完成 ${done} 件，跳过 ${skipped} 件` +
      (removePlain ? '，明文已删（双读运行时认 .hmenc）' : '，明文保留（双读）'));
    return;
  }
  console.error('用法: hmenc.mjs encrypt|decrypt|encrypt-assets|obf|key-id');
  process.exit(1);
}

if (import.meta.url === `file://${process.argv[1]}`) main();
