#!/usr/bin/env node
/**
 * LaDock Control Center & Monitoring Server (Node.js)
 * Menyediakan REST API, Server-Sent Events (SSE) untuk streaming logs & deploy,
 * kontrol container, upload arsip, manajemen DB sentral, dan konfigurasi.
 */

const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawn, execSync, execFileSync } = require('child_process');
const url = require('url');

const ROOT_DIR = path.resolve(__dirname, '..');
const PUBLIC_DIR = path.join(__dirname, 'public');
const CONFIG_FILE = path.join(ROOT_DIR, 'config.json');
const ENV_FILE = path.join(ROOT_DIR, '.ladock_db.env');
const SUMMARIES_FILE = path.join(ROOT_DIR, '.documentapps', 'summaries.json');
const UPLOADS_DIR = path.join(ROOT_DIR, 'uploads');
const LOGS_DIR = path.join(ROOT_DIR, 'logs');
const DEPLOY_QUEUE_DIR = path.join(LOGS_DIR, 'deploy-queues');

// Pastikan direktori uploads dan logs ada
if (!fs.existsSync(UPLOADS_DIR)) fs.mkdirSync(UPLOADS_DIR, { recursive: true });
if (!fs.existsSync(LOGS_DIR)) fs.mkdirSync(LOGS_DIR, { recursive: true });
if (!fs.existsSync(DEPLOY_QUEUE_DIR)) fs.mkdirSync(DEPLOY_QUEUE_DIR, { recursive: true });

function loadConfig() {
  try {
    if (fs.existsSync(CONFIG_FILE)) {
      return JSON.parse(fs.readFileSync(CONFIG_FILE, 'utf8'));
    }
  } catch (e) {
    console.error('Error loading config.json:', e);
  }
  return {
    deploy_root: './docker/apps',
    central_db: {
      container_name: 'ladock_mysql',
      port: 3310,
      volume_name: 'ladock_db_central_data'
    },
    dashboard: { port: 9090, auth_enabled: false, auth_token: 'admin123' }
  };
}

let config = loadConfig();
const PORT = process.env.PORT || (config.dashboard && config.dashboard.port) || 9090;

// Riwayat Deployment In-Memory + Persisted
const deployHistory = [];
const activeStreams = new Map();

function launchCheckpointQueue(deployId, statePath) {
  const logPath = path.join(LOGS_DIR, `${deployId}.log`);
  const batchScript = path.join(ROOT_DIR, 'scripts', 'deploy_batch.py');
  const logFd = fs.openSync(logPath, 'a', 0o600);
  let proc;
  try {
    proc = spawn('python3', [batchScript, 'run', '--state-file', statePath], {
      cwd: ROOT_DIR,
      detached: true,
      stdio: ['ignore', logFd, logFd]
    });
  } finally {
    fs.closeSync(logFd);
  }
  proc.unref();
  const historyItem = {
    id: deployId,
    args: 'batch deployment',
    status: 'running',
    started_at: new Date().toISOString(),
    log_file: logPath,
    resumable: false,
    cancellable: true
  };
  deployHistory.unshift(historyItem);

  activeStreams.set(deployId, { proc });
  proc.on('error', err => {
    fs.appendFileSync(logPath, `\n❌ Gagal menjalankan checkpoint: ${err.message}\n`);
    historyItem.status = 'failed';
    historyItem.resumable = true;
    historyItem.cancellable = false;
    historyItem.finished_at = new Date().toISOString();
    activeStreams.delete(deployId);
  });
  proc.on('close', code => {
    const completionMessage = `\n[SELESAI] Exit code: ${code}\n`;
    fs.appendFileSync(logPath, completionMessage);
    try {
      const state = JSON.parse(fs.readFileSync(statePath, 'utf8'));
      historyItem.status = state.status || (code === 0 ? 'success' : 'failed');
      historyItem.resumable = !['success', 'running'].includes(historyItem.status);
      historyItem.cancellable = false;
    } catch (err) {
      console.error(`Error reading deployment checkpoint ${deployId}:`, err.message);
      historyItem.status = code === 0 ? 'success' : 'failed';
      historyItem.resumable = historyItem.status !== 'success';
      historyItem.cancellable = false;
    }
    historyItem.finished_at = new Date().toISOString();
    activeStreams.delete(deployId);
  });
  return historyItem;
}

function checkpointProcessRunning(state, statePath) {
  const pid = Number(state.pid);
  if (!Number.isSafeInteger(pid) || pid <= 1) return false;
  try {
    process.kill(pid, 0);
    const stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
    const fields = stat.slice(stat.lastIndexOf(')') + 2).split(' ');
    if (fields[0] === 'Z' || Number(fields[2]) !== pid) return false;
    const command = fs.readFileSync(`/proc/${pid}/cmdline`, 'utf8');
    return command.includes(path.join(ROOT_DIR, 'scripts', 'deploy_batch.py')) &&
      command.includes(path.resolve(statePath));
  } catch (err) {
    return err.code === 'EPERM';
  }
}

function isCheckpointActive(state, statePath) {
  const tracked = activeStreams.get(state.id)?.proc;
  return Boolean(
    (tracked && tracked.exitCode === null && tracked.signalCode === null) ||
    checkpointProcessRunning(state, statePath)
  );
}

function readCheckpointHistory() {
  return fs.readdirSync(DEPLOY_QUEUE_DIR)
    .filter(name => name.endsWith('.json'))
    .flatMap(name => {
      try {
        const statePath = path.join(DEPLOY_QUEUE_DIR, name);
        const state = JSON.parse(fs.readFileSync(statePath, 'utf8'));
        if (!state.id || !Array.isArray(state.jobs)) return [];
        const active = isCheckpointActive(state, statePath);
        const status = state.status === 'running' && !active
          ? 'interrupted'
          : state.status === 'pending' && active
            ? 'running'
            : state.status || 'unknown';
        return [{
          id: state.id,
          args: `batch deployment (${state.jobs.length} project)`,
          status,
          started_at: state.started_at || state.created_at,
          finished_at: state.finished_at || undefined,
          log_file: path.join(LOGS_DIR, `${state.id}.log`),
          resumable: !['success', 'running'].includes(status),
          cancellable: status === 'running'
        }];
      } catch (err) {
        console.error(`Error reading deployment checkpoint ${name}:`, err.message);
        return [];
      }
    })
    .sort((a, b) => new Date(b.started_at || 0) - new Date(a.started_at || 0));
}

// Helper Response JSON
function sendJSON(res, data, statusCode = 200) {
  res.writeHead(statusCode, {
    'Content-Type': 'application/json',
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Headers': 'Content-Type, Authorization, x-auth-token',
    'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
    'Cache-Control': 'no-cache'
  });
  res.end(JSON.stringify(data));
}

function sendError(res, message, statusCode = 400) {
  sendJSON(res, { success: false, error: message }, statusCode);
}

// Helper Autentikasi Minimal
function checkAuth(req) {
  config = loadConfig();
  if (!config.dashboard || !config.dashboard.auth_enabled) return true;
  const token = req.headers['x-auth-token'] || req.headers['authorization']?.replace('Bearer ', '');
  return token === config.dashboard.auth_token;
}

// Ambil Stats Docker CPU & RAM
function getDockerStats() {
  try {
    const raw = execSync('docker stats --no-stream --format "{{json .}}"', { timeout: 4000 }).toString();
    const stats = {};
    raw.trim().split('\n').forEach(line => {
      if (line) {
        try {
          const s = JSON.parse(line);
          stats[s.Name] = s;
          stats[s.ID] = s;
        } catch (_) {}
      }
    });
    return stats;
  } catch (_) {
    return {};
  }
}

// Kumpulkan Data Status Cluster & Central DB
function getClusterStatus() {
  const cfg = loadConfig();
  const dbContainerName = (cfg.central_db && cfg.central_db.container_name) || 'ladock_mysql';
  const statsMap = getDockerStats();

  let containers = [];
  let dockerAvailable = true;
  try {
    const names = execSync('docker ps -a --format "{{.Names}}"', { timeout: 4000 }).toString().trim().split('\n').filter(Boolean);
    if (names.length > 0) {
      const inspectRaw = execSync(`docker inspect ${names.join(' ')}`, { timeout: 6000 }).toString();
      const rawContainers = JSON.parse(inspectRaw);

      containers = rawContainers.map(c => {
        const cName = c.Name.replace(/^\//, '');
        const state = c.State?.Status || 'unknown';
        const isRunning = state === 'running';
        const ports = [];
        const portBindings = c.NetworkSettings?.Ports || {};
        let webUrl = null;
        let dbPort = null;

        for (const [cp, bindings] of Object.entries(portBindings)) {
          if (bindings && bindings.length > 0) {
            bindings.forEach(b => {
              const hPort = b.HostPort;
              ports.push({ container_port: cp, host_port: hPort });
              if (cp.startsWith('80') && !webUrl && hPort) webUrl = `http://localhost:${hPort}`;
              if (cp.startsWith('3306')) dbPort = hPort;
            });
          }
        }

        const stat = statsMap[cName] || {};
        return {
          id: c.Id.substring(0, 12),
          name: cName,
          state,
          is_running: isRunning,
          compose_project: c.Config?.Labels?.['com.docker.compose.project'] || null,
          image: c.Config?.Image,
          ports,
          web_url: webUrl,
          db_port: dbPort,
          stats: {
            cpu: stat.CPUPerc || '0.00%',
            memory: stat.MemUsage || '0B / 0B',
            mem_perc: stat.MemPerc || '0.00%'
          }
        };
      });
    }
  } catch (err) {
    dockerAvailable = false;
    console.error('Error inspecting docker containers:', err.message);
  }

  // Cek Central DB
  const centralDbContainer = containers.find(c => c.name === dbContainerName);
  const centralDbStatus = {
    container_name: dbContainerName,
    running: centralDbContainer ? centralDbContainer.is_running : false,
    port: (cfg.central_db && cfg.central_db.port) || 3310,
    volume_name: (cfg.central_db && cfg.central_db.volume_name) || 'ladock_db_central_data',
    network: (cfg.central_db && cfg.central_db.network) || 'ladock_net'
  };

  return {
    central_db: centralDbStatus,
    docker_available: dockerAvailable,
    summary: {
      total: containers.length,
      running: containers.filter(c => c.is_running).length,
      stopped: containers.filter(c => !c.is_running).length
    },
    containers
  };
}

// Scan Aplikasi yang Ter-deploy
function getDeployedApps(containers = null, dockerAvailable = false) {
  const cfg = loadConfig();
  const deployRoot = path.resolve(ROOT_DIR, cfg.deploy_root || './docker');
  const apps = [];

  const checkDir = (dirPath) => {
    if (!fs.existsSync(dirPath)) return;
    const entries = fs.readdirSync(dirPath, { withFileTypes: true });
    for (const ent of entries) {
      if (ent.isDirectory()) {
        const appDir = path.join(dirPath, ent.name);
        const stackJsonPath = path.join(appDir, 'stack.json');
        const composePath = path.join(appDir, 'docker-compose.yml');
        const legacyComposePath = path.join(appDir, '.docker-compose-app.yml');

        if (fs.existsSync(stackJsonPath) || fs.existsSync(composePath) || fs.existsSync(legacyComposePath)) {
          let stackData = {};
          if (fs.existsSync(stackJsonPath)) {
            try { stackData = JSON.parse(fs.readFileSync(stackJsonPath, 'utf8')); } catch (_) {}
          }

          let creds = {};
          const credsFile = path.join(appDir, '.credentials.env');
          if (fs.existsSync(credsFile)) {
            fs.readFileSync(credsFile, 'utf8').split('\n').forEach(line => {
              if (line && line.includes('=')) {
                const [k, v] = line.split('=');
                creds[k.trim()] = v.trim();
              }
            });
          }

          const projectName = ent.name.toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '');
          const appContainers = Array.isArray(containers)
            ? containers.filter(container => {
              if (container.compose_project) {
                return container.compose_project === `${projectName}_app_stack`;
              }
              return container.name === `${projectName}_app` ||
                container.name === `${projectName}_gateway` ||
                container.name === `app_${projectName}` ||
                container.name === `gateway_${projectName}` ||
                (container.name.startsWith(`${projectName}_`) && container.name.endsWith('_app'));
            })
            : [];
          const runningContainers = appContainers.filter(container => container.is_running);

          apps.push({
            name: ent.name,
            path: appDir,
            has_src: fs.existsSync(path.join(appDir, 'src')),
            has_compose: fs.existsSync(composePath),
            container_status: !dockerAvailable
              ? 'unknown'
              : runningContainers.length > 0
                ? 'running'
                : appContainers.length > 0
                  ? 'stopped'
                  : 'not_deployed',
            container_count: dockerAvailable ? appContainers.length : null,
            running_container_count: dockerAvailable ? runningContainers.length : null,
            stack: stackData,
            credentials: creds,
            db_folder: path.join(ROOT_DIR, 'mysql', 'db', ent.name)
          });
        }
      }
    }
  };

  checkDir(deployRoot);
  return apps;
}

// Multipart Form Parser Sederhana untuk Upload File
function parseMultipart(req, uploadDir) {
  return new Promise((resolve, reject) => {
    const boundary = req.headers['content-type']?.split('boundary=')[1];
    if (!boundary) return reject(new Error('No boundary in multipart form'));

    const chunks = [];
    req.on('data', chunk => chunks.push(chunk));
    req.on('end', () => {
      const buffer = Buffer.concat(chunks);
      const boundaryBuf = Buffer.from('--' + boundary);
      let startIdx = buffer.indexOf(boundaryBuf);

      while (startIdx !== -1) {
        const nextIdx = buffer.indexOf(boundaryBuf, startIdx + boundaryBuf.length);
        if (nextIdx === -1) break;

        const part = buffer.subarray(startIdx + boundaryBuf.length, nextIdx);
        const headerEnd = part.indexOf(Buffer.from('\r\n\r\n'));
        if (headerEnd !== -1) {
          const headersStr = part.subarray(0, headerEnd).toString('utf8');
          const fileBody = part.subarray(headerEnd + 4, part.length - 2);

          const fnMatch = headersStr.match(/filename="([^"]+)"/);
          if (fnMatch) {
            const rawFilename = fnMatch[1];
            const safeFilename = path.basename(rawFilename).replace(/[^a-zA-Z0-9_\.-]/g, '_');
            const destPath = path.join(uploadDir, `${crypto.randomBytes(8).toString('hex')}_${safeFilename}`);
            fs.writeFileSync(destPath, fileBody);
            return resolve({ filename: path.basename(destPath), path: destPath, size: fileBody.length });
          }
        }
        startIdx = nextIdx;
      }
      reject(new Error('File tidak ditemukan dalam form data.'));
    });
    req.on('error', reject);
  });
}

// HTTP Server
const server = http.createServer(async (req, res) => {
  const parsedUrl = url.parse(req.url, true);
  const pathname = parsedUrl.pathname;
  const method = req.method;

  // CORS preflight
  if (method === 'OPTIONS') {
    res.writeHead(204, {
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Headers': 'Content-Type, Authorization, x-auth-token',
      'Access-Control-Allow-Methods': 'GET, POST, OPTIONS'
    });
    res.end();
    return;
  }

  // 1. API: Login
  if (pathname === '/api/auth/login' && method === 'POST') {
    let body = '';
    req.on('data', c => body += c);
    req.on('end', () => {
      try {
        const { token } = JSON.parse(body || '{}');
        const cfg = loadConfig();
        const expected = (cfg.dashboard && cfg.dashboard.auth_token) || 'admin123';
        if (token === expected) {
          sendJSON(res, { success: true, token });
        } else {
          sendError(res, 'Token salah', 401);
        }
      } catch (e) {
        sendError(res, e.message);
      }
    });
    return;
  }

  // Auth gate untuk API
  if (pathname.startsWith('/api/') && pathname !== '/api/auth/login') {
    if (!checkAuth(req)) {
      sendError(res, 'Unauthorized - Masukkan token yang valid', 401);
      return;
    }
  }

  // 2. API: Status Cluster & DB Sentral
  if (pathname === '/api/status' && method === 'GET') {
    const data = getClusterStatus();
    sendJSON(res, data);
    return;
  }

  // 3. API: Daftar Aplikasi Ter-deploy
  if (pathname === '/api/apps' && method === 'GET') {
    const clusterStatus = getClusterStatus();
    const apps = getDeployedApps(clusterStatus.containers, clusterStatus.docker_available);
    sendJSON(res, { apps });
    return;
  }

  if (pathname === '/api/ports/available' && method === 'GET') {
    const cfg = loadConfig();
    const defaultStart = Number(cfg.default_ports?.gateway_http || 8080);
    const startPort = parsedUrl.query.start === undefined
      ? defaultStart
      : Number(parsedUrl.query.start);
    if (!Number.isInteger(startPort) || startPort < 1024 || startPort > 65535) {
      sendError(res, 'Port awal harus berupa angka antara 1024 dan 65535.', 400);
      return;
    }

    try {
      const helper = path.join(ROOT_DIR, 'scripts', 'find_free_ports.py');
      const result = execFileSync('python3', [
        helper,
        '--start', String(startPort),
        '--count', '1',
        '--exclude', String(cfg.central_db?.port || 3310)
      ], { cwd: ROOT_DIR, encoding: 'utf8', timeout: 5000 });
      sendJSON(res, JSON.parse(result));
    } catch (err) {
      console.error('Error checking available deploy ports:', err.message);
      sendError(res, 'Gagal memeriksa port. Pastikan Docker dan Python tersedia.', 500);
    }
    return;
  }

  // 4. API: Upload Arsip (.zip, .tar.gz, dll.)
  if (pathname === '/api/upload' && method === 'POST') {
    try {
      const fileInfo = await parseMultipart(req, UPLOADS_DIR);
      sendJSON(res, { success: true, file: fileInfo });
    } catch (err) {
      sendError(res, err.message, 400);
    }
    return;
  }

  // 5. API: Jalankan Deploy (deploy.sh)
  if (pathname === '/api/deploy' && method === 'POST') {
    let body = '';
    req.on('data', c => body += c);
    req.on('end', () => {
      try {
        const params = JSON.parse(body || '{}');
        if (params.memory_limit !== undefined && params.memory_limit !== '' &&
            (typeof params.memory_limit !== 'string' ||
             !/^[1-9]\d*(?:\.\d+)?(?:[bBkKmMgG]|[kKmMgG][bB])?$/.test(params.memory_limit))) {
          sendError(res, 'Batas memori tidak valid. Gunakan ukuran seperti 512M atau 1G.', 400);
          return;
        }
        if (params.replace_existing !== undefined && typeof params.replace_existing !== 'boolean') {
          sendError(res, 'Opsi penggantian deployment tidak valid.', 400);
          return;
        }
        if (params.jobs !== undefined && !Array.isArray(params.jobs)) {
          sendError(res, 'Daftar project deployment tidak valid.', 400);
          return;
        }
        const deploymentJobs = params.jobs || (
          params.archive ? [{ archive: params.archive }] :
            params.path ? [{ path: params.path }] : []
        );
        if (deploymentJobs.length < 1 || deploymentJobs.length > 100) {
          sendError(res, 'Deployment harus berisi 1 sampai 100 project.', 400);
          return;
        }
        const invalidJob = deploymentJobs.some(job => {
          if (!job || typeof job !== 'object') return true;
          const hasPath = typeof job.path === 'string' && job.path.trim().length > 0;
          const hasArchive = typeof job.archive === 'string' && job.archive.trim().length > 0;
          return Number(hasPath) + Number(hasArchive) !== 1;
        });
        if (invalidJob) {
          sendError(res, 'Setiap project harus memiliki tepat satu path folder atau path arsip.', 400);
          return;
        }
        if (params.replace_existing && deploymentJobs.some(job => !job.archive)) {
          sendError(res, 'Backup dan penggantian deployment hanya tersedia untuk arsip.', 400);
          return;
        }

        const deployId = `deploy_${Date.now()}_${crypto.randomBytes(4).toString('hex')}`;
        const deployArgs = job => {
          const cmdArgs = [];
          if (job.archive) cmdArgs.push(`--archive=${job.archive}`);
          else cmdArgs.push(job.path);
          cmdArgs.push(String(params.http_port || 'auto'));
          if (params.db_port) cmdArgs.push(String(params.db_port));
          if (params.php_version) cmdArgs.push(String(params.php_version));
          if (params.force_import) cmdArgs.push('--force-import');
          if (params.skip_import) cmdArgs.push('--skip-import');
          if (params.replace_existing) cmdArgs.push('--replace-existing');
          if (params.mode) cmdArgs.push(`--mode=${params.mode}`);
          if (params.memory_limit) cmdArgs.push(`--memory-limit=${params.memory_limit}`);
          return cmdArgs;
        };
        const statePath = path.join(DEPLOY_QUEUE_DIR, `${deployId}.json`);
        const state = {
          id: deployId,
          created_at: new Date().toISOString(),
          updated_at: new Date().toISOString(),
          started_at: null,
          finished_at: null,
          status: 'pending',
          deploy_script: path.join(ROOT_DIR, 'deploy.sh'),
          options: [],
          jobs: deploymentJobs.map(job => {
            const target = job.archive || job.path;
            return {
              target,
              archive: Boolean(job.archive),
              args: deployArgs(job),
              status: 'pending',
              attempts: 0,
              started_at: null,
              finished_at: null,
              exit_code: null,
              deploy_started: false
            };
          })
        };
        fs.writeFileSync(statePath, `${JSON.stringify(state, null, 2)}\n`, { mode: 0o600 });
        const historyItem = launchCheckpointQueue(deployId, statePath);
        sendJSON(res, { success: true, deploy_id: deployId, history: historyItem });
      } catch (err) {
        sendError(res, err.message);
      }
    });
    return;
  }

  if (pathname === '/api/deploy/resume' && method === 'POST') {
    let body = '';
    req.on('data', c => body += c);
    req.on('end', () => {
      try {
        const { deploy_id: deployId } = JSON.parse(body || '{}');
        if (typeof deployId !== 'string' || !/^deploy_[A-Za-z0-9_-]+$/.test(deployId)) {
          sendError(res, 'ID checkpoint tidak valid.', 400);
          return;
        }
        const statePath = path.join(DEPLOY_QUEUE_DIR, `${deployId}.json`);
        if (!fs.existsSync(statePath)) {
          sendError(res, 'Checkpoint deployment tidak ditemukan.', 404);
          return;
        }
        const state = JSON.parse(fs.readFileSync(statePath, 'utf8'));
        if (state.status === 'success') {
          sendError(res, 'Checkpoint deployment tersebut sudah berhasil.', 409);
          return;
        }
        if (isCheckpointActive(state, statePath)) {
          sendError(res, 'Deployment tersebut masih berjalan.', 409);
          return;
        }
        const historyItem = launchCheckpointQueue(deployId, statePath);
        sendJSON(res, { success: true, deploy_id: deployId, history: historyItem });
      } catch (err) {
        sendError(res, err.message);
      }
    });
    return;
  }

  if (pathname === '/api/deploy/cancel' && method === 'POST') {
    let body = '';
    req.on('data', c => body += c);
    req.on('end', () => {
      try {
        const { deploy_id: deployId } = JSON.parse(body || '{}');
        if (typeof deployId !== 'string' || !/^deploy_[A-Za-z0-9_-]+$/.test(deployId)) {
          sendError(res, 'ID deployment tidak valid.', 400);
          return;
        }
        const statePath = path.join(DEPLOY_QUEUE_DIR, `${deployId}.json`);
        if (!fs.existsSync(statePath)) {
          sendError(res, 'Checkpoint deployment tidak ditemukan.', 404);
          return;
        }
        const cancelWhenReady = () => {
          try {
            const state = JSON.parse(fs.readFileSync(statePath, 'utf8'));
            if (state.status === 'running' && checkpointProcessRunning(state, statePath)) {
              const cancelPath = statePath.replace(/\.json$/, '.cancel');
              fs.writeFileSync(cancelPath, 'cancel\n', { mode: 0o600 });
              try {
                process.kill(-Number(state.pid), 'SIGTERM');
              } catch (err) {
                fs.rmSync(cancelPath, { force: true });
                if (err.code === 'ESRCH') {
                  sendError(res, 'Deployment sudah berhenti; silakan lanjutkan dari riwayat.', 409);
                  return;
                }
                throw err;
              }
              sendJSON(res, { success: true, deploy_id: deployId, status: 'cancelling' });
              return;
            }

            const tracked = activeStreams.get(deployId)?.proc;
            if (
              tracked && tracked.exitCode === null && tracked.signalCode === null &&
              Date.now() < cancelDeadline
            ) {
              setTimeout(cancelWhenReady, 50);
              return;
            }
            sendError(res, 'Deployment tersebut tidak sedang berjalan.', 409);
          } catch (err) {
            sendError(res, err.message);
          }
        };
        const cancelDeadline = Date.now() + 5000;
        cancelWhenReady();
      } catch (err) {
        sendError(res, err.message);
      }
    });
    return;
  }

  // 6. API: SSE Streaming untuk Deploy Logs
  if (pathname === '/api/deploy/stream' && method === 'GET') {
    const deployId = parsedUrl.query.deployId;
    if (typeof deployId !== 'string' || !/^deploy_[A-Za-z0-9_-]+$/.test(deployId)) {
      sendError(res, 'ID deployment tidak valid.', 400);
      return;
    }
    const statePath = path.join(DEPLOY_QUEUE_DIR, `${deployId}.json`);
    const logPath = path.join(LOGS_DIR, `${deployId}.log`);
    if (!fs.existsSync(statePath)) {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        'Cache-Control': 'no-cache',
        'Connection': 'keep-alive',
        'Access-Control-Allow-Origin': '*'
      });
      if (fs.existsSync(logPath)) {
        const content = fs.readFileSync(logPath, 'utf8');
        res.write(`data: ${JSON.stringify({ message: content })}\n\n`);
      } else {
        res.write(`data: ${JSON.stringify({ message: 'Tidak ada log untuk deploy ID ini.' })}\n\n`);
      }
      res.write(`data: ${JSON.stringify({ message: '[STREAM_END]' })}\n\n`);
      res.end();
      return;
    }

    res.writeHead(200, {
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache',
      'Connection': 'keep-alive',
      'Access-Control-Allow-Origin': '*'
    });

    const sendEvent = (msg) => {
      res.write(`data: ${JSON.stringify({ message: msg })}\n\n`);
    };

    let offset = 0;
    let reading = false;
    let closed = false;
    let logStream = null;
    const closeStream = () => {
      if (closed) return;
      closed = true;
      clearInterval(poll);
      if (logStream) logStream.destroy();
    };
    const finishIfComplete = (state, status) => {
      if (closed || status === 'running' || status === 'pending') return;
      let logSize = 0;
      try {
        logSize = fs.statSync(logPath).size;
      } catch (err) {
        if (err.code !== 'ENOENT') throw err;
      }
      if (reading || offset < logSize) return;
      const code = status === 'success' ? 0 : status === 'failed' ? 1 : 130;
      sendEvent(`[SELESAI] Exit code: ${code}\n`);
      sendEvent('[STREAM_END]');
      closeStream();
      res.end();
    };
    const poll = setInterval(() => {
      if (closed || res.destroyed) {
        closeStream();
        return;
      }
      try {
        const state = JSON.parse(fs.readFileSync(statePath, 'utf8'));
        let status = state.status || 'unknown';
        const active = isCheckpointActive(state, statePath);
        if (status === 'running' && !active) status = 'interrupted';
        if (status === 'pending' && active) status = 'running';
        if (status === 'pending' && !active) status = 'interrupted';

        if (!reading && fs.existsSync(logPath)) {
          const logSize = fs.statSync(logPath).size;
          if (logSize > offset) {
            reading = true;
            logStream = fs.createReadStream(logPath, { start: offset, end: logSize - 1 });
            logStream.on('data', chunk => {
              offset += chunk.length;
              sendEvent(chunk.toString('utf8'));
            });
            logStream.on('error', err => {
              console.error(`Error streaming deployment log ${deployId}:`, err.message);
              closeStream();
              if (!res.destroyed) res.end();
            });
            logStream.on('end', () => {
              reading = false;
              logStream = null;
              finishIfComplete(state, status);
            });
          }
        }
        finishIfComplete(state, status);
      } catch (err) {
        console.error(`Error streaming deployment ${deployId}:`, err.message);
        closeStream();
        if (!res.destroyed) res.end();
      }
    }, 250);
    res.on('close', closeStream);
    return;
  }

  // 7. API: Deploy History
  if (pathname === '/api/deploy/history' && method === 'GET') {
    const historyById = new Map(readCheckpointHistory().map(item => [item.id, item]));
    deployHistory.forEach(item => historyById.set(item.id, item));
    sendJSON(res, { history: [...historyById.values()].sort(
      (a, b) => new Date(b.started_at || 0) - new Date(a.started_at || 0)
    ) });
    return;
  }

  // 8. API: Container Action (start/stop/restart)
  if (pathname === '/api/container/action' && method === 'POST') {
    let body = '';
    req.on('data', c => body += c);
    req.on('end', () => {
      try {
        const { name, action } = JSON.parse(body || '{}');
        if (!name || !['start', 'stop', 'restart'].includes(action)) {
          return sendError(res, 'Parameter name atau action tidak valid.');
        }
        execSync(`docker ${action} ${name}`, { timeout: 15000 });
        sendJSON(res, { success: true, message: `Container ${name} berhasil di-${action}.` });
      } catch (err) {
        sendError(res, err.message);
      }
    });
    return;
  }

  // 9. API: App Action (destroy / redeploy)
  if (pathname === '/api/app/action' && method === 'POST') {
    let body = '';
    req.on('data', c => body += c);
    req.on('end', () => {
      try {
        const { app_path, action } = JSON.parse(body || '{}');
        if (!['destroy', 'redeploy'].includes(action)) {
          return sendError(res, 'Aksi tidak didukung.');
        }
        if (typeof app_path !== 'string' || !app_path.trim()) {
          return sendError(res, 'Path aplikasi tidak valid.');
        }
        const requestedPath = path.resolve(ROOT_DIR, app_path);
        const app = getDeployedApps().find(candidate => path.resolve(candidate.path) === requestedPath);
        if (!app) return sendError(res, 'Aplikasi tidak ditemukan di direktori deployment yang dikonfigurasi.', 404);

        if (action === 'destroy') {
          const destroyScript = path.join(ROOT_DIR, 'destroy.sh');
          execFileSync('bash', [destroyScript, app.path], {
            timeout: 60000,
            cwd: ROOT_DIR,
            encoding: 'utf8'
          });
          return sendJSON(res, {
            success: true,
            message: `Container dan network Compose aplikasi '${app.name}' dibersihkan. Source, image, dan data database tetap dipertahankan.`
          });
        }

        if (action === 'redeploy') {
          const deployScript = path.join(ROOT_DIR, 'deploy.sh');
          execFileSync('bash', [deployScript, app.path, '--replace-existing'], {
            timeout: 60000,
            cwd: ROOT_DIR
          });
          return sendJSON(res, { success: true, message: `Aplikasi berhasil di-redeploy.` });
        }
      } catch (err) {
        const details = err.stderr?.toString().trim() || err.stdout?.toString().trim();
        sendError(res, details || err.message, err.statusCode || 500);
      }
    });
    return;
  }

  // 10. API: Database Backup / Dump
  if (pathname === '/api/db/dump' && method === 'POST') {
    let body = '';
    req.on('data', c => body += c);
    req.on('end', () => {
      try {
        const { app_name, db_name } = JSON.parse(body || '{}');
        if (!app_name) return sendError(res, 'Nama aplikasi diperlukan.');
        const dumpScript = path.join(ROOT_DIR, 'scripts', 'db_dump.sh');
        const out = execSync(`bash "${dumpScript}" "${app_name}" ${db_name ? `"${db_name}"` : ''}`, { timeout: 30000, cwd: ROOT_DIR }).toString();
        sendJSON(res, { success: true, message: out });
      } catch (err) {
        sendError(res, err.message);
      }
    });
    return;
  }

  // 11. API: Database Restore
  if (pathname === '/api/db/restore' && method === 'POST') {
    let body = '';
    req.on('data', c => body += c);
    req.on('end', () => {
      try {
        const { app_name, sql_file, db_name } = JSON.parse(body || '{}');
        if (!app_name) return sendError(res, 'Nama aplikasi diperlukan.');
        const restoreScript = path.join(ROOT_DIR, 'scripts', 'db_restore.sh');
        const out = execSync(`bash "${restoreScript}" "${app_name}" ${sql_file ? `"${sql_file}"` : ''} ${db_name ? `"${db_name}"` : ''}`, { timeout: 30000, cwd: ROOT_DIR }).toString();
        sendJSON(res, { success: true, message: out });
      } catch (err) {
        sendError(res, err.message);
      }
    });
    return;
  }

  // 12. API: List Database & Dump Files
  if (pathname === '/api/db/list' && method === 'GET') {
    const dbDir = path.join(ROOT_DIR, 'mysql', 'db');
    const dbFolders = [];
    if (fs.existsSync(dbDir)) {
      fs.readdirSync(dbDir, { withFileTypes: true }).forEach(ent => {
        if (ent.isDirectory()) {
          const appDbPath = path.join(dbDir, ent.name);
          const files = fs.readdirSync(appDbPath).map(f => {
            const stat = fs.statSync(path.join(appDbPath, f));
            return { name: f, size: stat.size, mtime: stat.mtime };
          });
          dbFolders.push({ app_name: ent.name, files });
        }
      });
    }
    sendJSON(res, { folders: dbFolders });
    return;
  }

  // 13. API: Live Logs SSE Streaming Container
  if (pathname === '/api/logs/stream' && method === 'GET') {
    const cName = parsedUrl.query.container;
    const tail = parsedUrl.query.tail || '100';
    if (!cName) return sendError(res, 'Missing container name parameter');

    res.writeHead(200, {
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache',
      'Connection': 'keep-alive',
      'Access-Control-Allow-Origin': '*'
    });

    const proc = spawn('docker', ['logs', '-f', '--tail', String(tail), '--timestamps', cName]);
    proc.stdout.on('data', d => res.write(`data: ${JSON.stringify({ log: d.toString() })}\n\n`));
    proc.stderr.on('data', d => res.write(`data: ${JSON.stringify({ log: d.toString() })}\n\n`));

    req.on('close', () => proc.kill());
    return;
  }

  // 14. API: Download Container Logs
  if (pathname === '/api/logs/download' && method === 'GET') {
    const cName = parsedUrl.query.container;
    if (!cName) return sendError(res, 'Missing container name');
    try {
      const logs = execSync(`docker logs --timestamps ${cName}`, { timeout: 10000 }).toString();
      res.writeHead(200, {
        'Content-Type': 'text/plain; charset=utf-8',
        'Content-Disposition': `attachment; filename="${cName}_logs.txt"`
      });
      res.end(logs);
    } catch (err) {
      sendError(res, err.message);
    }
    return;
  }

  // 15. API: Get & Update Config
  if (pathname === '/api/config') {
    if (method === 'GET') {
      const configJson = fs.existsSync(CONFIG_FILE) ? fs.readFileSync(CONFIG_FILE, 'utf8') : '{}';
      const ladockEnv = fs.existsSync(ENV_FILE) ? fs.readFileSync(ENV_FILE, 'utf8') : '';
      sendJSON(res, { config: configJson, env: ladockEnv });
    } else if (method === 'POST') {
      let body = '';
      req.on('data', c => body += c);
      req.on('end', () => {
        try {
          const { config: newConfig, env: newEnv } = JSON.parse(body || '{}');
          if (newConfig !== undefined) {
            JSON.parse(newConfig); // Validasi format json
            fs.writeFileSync(CONFIG_FILE, newConfig, 'utf8');
          }
          if (newEnv !== undefined) {
            fs.writeFileSync(ENV_FILE, newEnv, 'utf8');
          }
          sendJSON(res, { success: true, message: 'Konfigurasi berhasil disimpan.' });
        } catch (err) {
          sendError(res, 'Format JSON config tidak valid: ' + err.message);
        }
      });
    }
    return;
  }

  // 16. API: Summaries.json
  if (pathname === '/api/summaries' && method === 'GET') {
    if (fs.existsSync(SUMMARIES_FILE)) {
      try {
        const data = JSON.parse(fs.readFileSync(SUMMARIES_FILE, 'utf8'));
        sendJSON(res, data);
        return;
      } catch (_) {}
    }
    sendJSON(res, {});
    return;
  }

  // 17. Serve Static Files (HTML/CSS/JS di monitor/public)
  let filePath = path.join(PUBLIC_DIR, pathname === '/' ? 'index.html' : pathname);
  if (!fs.existsSync(filePath) || fs.statSync(filePath).isDirectory()) {
    filePath = path.join(PUBLIC_DIR, 'index.html');
  }

  const ext = path.extname(filePath).toLowerCase();
  const mimeTypes = {
    '.html': 'text/html',
    '.css': 'text/css',
    '.js': 'application/javascript',
    '.json': 'application/json',
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.svg': 'image/svg+xml'
  };

  const contentType = mimeTypes[ext] || 'application/octet-stream';
  fs.readFile(filePath, (err, content) => {
    if (err) {
      res.writeHead(404, { 'Content-Type': 'text/plain' });
      res.end('404 Not Found');
    } else {
      res.writeHead(200, { 'Content-Type': contentType });
      res.end(content);
    }
  });
});

server.listen(PORT, '0.0.0.0', () => {
  console.log('======================================================');
  console.log(`  LaDock Control Center & Monitoring aktif!`);
  console.log(`  Akses Web : http://localhost:${PORT}`);
  console.log('======================================================');
});
