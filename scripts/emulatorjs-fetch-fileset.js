#!/usr/bin/env node
// Downloads the EmulatorJS default fileset via public IPFS gateway
// because the linuxserver IPFS peer (65.109.29.184) is dead (repo archived Jul 2025)

const fs = require('fs');
const fsp = require('fs').promises;
const path = require('path');
const https = require('https');
const http = require('http');

const GATEWAY = process.env.IPFS_GATEWAY || 'https://ipfs.io/ipfs/';
const MANIFEST = '/emulatorjs/metadata/default_files.json';
const DATA_ROOT = '/data/';
const CONCURRENCY = 4;
const TIMEOUT_MS = 30000;
const MAX_RETRIES = 3;

function download(url, dest, retries) {
  retries = retries || 0;
  return new Promise((resolve, reject) => {
    const proto = url.startsWith('https') ? https : http;
    const req = proto.get(url, { timeout: TIMEOUT_MS }, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        return download(res.headers.location, dest, retries).then(resolve).catch(reject);
      }
      if (res.statusCode !== 200) {
        res.resume();
        if (retries < MAX_RETRIES) {
          return setTimeout(() => download(url, dest, retries + 1).then(resolve).catch(reject), 2000);
        }
        return reject(new Error('HTTP ' + res.statusCode + ' for ' + url));
      }
      const ws = fs.createWriteStream(dest);
      res.pipe(ws);
      ws.on('finish', () => { ws.close(); resolve(); });
      ws.on('error', reject);
    });
    req.on('timeout', () => {
      req.destroy();
      if (retries < MAX_RETRIES) {
        setTimeout(() => download(url, dest, retries + 1).then(resolve).catch(reject), 2000);
      } else {
        reject(new Error('Timeout for ' + url));
      }
    });
    req.on('error', (e) => {
      if (retries < MAX_RETRIES) {
        setTimeout(() => download(url, dest, retries + 1).then(resolve).catch(reject), 2000);
      } else {
        reject(e);
      }
    });
  });
}

async function main() {
  const manifest = JSON.parse(fs.readFileSync(MANIFEST, 'utf8'));
  const dirs = manifest.filter(f => f.file.endsWith('/'));
  const files = manifest.filter(f => !f.file.endsWith('/'));

  // Create all directories
  for (const d of dirs) {
    const dir = d.file.replace('/data/', DATA_ROOT);
    await fsp.mkdir(dir, { recursive: true });
  }
  console.log('Created ' + dirs.length + ' directories');

  // Filter to files not yet downloaded
  const needed = files.filter(f => {
    const dest = f.file.replace('/data/', DATA_ROOT);
    try {
      const stat = fs.statSync(dest);
      return stat.size === 0; // re-download empty placeholders
    } catch (e) {
      return true;
    }
  });
  console.log('Files to download: ' + needed.length + '/' + files.length);

  let done = 0;
  let failed = 0;
  const errors = [];

  async function worker(queue) {
    while (queue.length > 0) {
      const item = queue.shift();
      const dest = item.file.replace('/data/', DATA_ROOT);
      const url = GATEWAY + item.cid;
      await fsp.mkdir(path.dirname(dest), { recursive: true });
      try {
        await download(url, dest);
        done++;
        if (done % 10 === 0 || done === needed.length) {
          process.stdout.write('\r  ' + done + '/' + needed.length + ' downloaded (' + failed + ' failed)');
        }
      } catch (e) {
        failed++;
        errors.push(item.file + ': ' + e.message);
      }
    }
  }

  const queue = needed.slice();
  const workers = [];
  for (let i = 0; i < Math.min(CONCURRENCY, queue.length); i++) {
    workers.push(worker(queue));
  }
  await Promise.all(workers);
  console.log('\nDone: ' + done + ' downloaded, ' + failed + ' failed');
  if (errors.length > 0) {
    console.log('Errors:');
    errors.forEach(e => console.log('  ' + e));
  }
}

main().catch(e => { console.error(e); process.exit(1); });
