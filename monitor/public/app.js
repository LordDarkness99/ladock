/**
 * LaDock Control Center & Monitor v3.0 - Frontend Logic
 */

let activeDeployEventSource = null;
let activeDeployId = null;
let activeLogEventSource = null;
let globalClusterData = null;

function setDeployProgress(percent, label) {
  const box = document.getElementById('deploy-progress');
  const value = document.getElementById('deploy-progress-value');
  const fill = document.getElementById('deploy-progress-fill');
  const text = document.getElementById('deploy-progress-label');
  const track = box?.querySelector('[role="progressbar"]');
  if (!box || !value || !fill || !text) return;
  const safePercent = Math.max(0, Math.min(100, Math.round(percent)));
  box.hidden = false;
  value.innerText = `${safePercent}%`;
  text.innerText = label || 'Memproses deployment...';
  fill.style.width = `${safePercent}%`;
  if (track) track.setAttribute('aria-valuenow', String(safePercent));
}

// Tab Switching
function switchTab(tabId) {
  document.querySelectorAll('.nav-tab').forEach(t => {
    t.classList.remove('active');
    t.removeAttribute('aria-current');
  });
  document.querySelectorAll('.tab-pane').forEach(p => p.classList.remove('active'));

  const tabBtn = document.querySelector(`.nav-tab[data-tab="${tabId}"]`);
  const pane = document.getElementById(tabId);
  if (tabBtn) {
    tabBtn.classList.add('active');
    tabBtn.setAttribute('aria-current', 'page');
  }
  if (pane) pane.classList.add('active');

  // Load specific data on tab switch
  if (tabId === 'tab-apps') loadDeployedApps();
  if (tabId === 'tab-database') loadDbFiles();
  if (tabId === 'tab-config') { loadConfigData(); loadSummariesData(); }
  if (tabId === 'tab-logs') { loadContainerSelect(); loadDeployHistory(); }
}

document.querySelectorAll('.nav-tab').forEach(btn => {
  btn.addEventListener('click', () => switchTab(btn.getAttribute('data-tab')));
});

// Toast Helper
function showToast(message, type = 'info') {
  const container = document.getElementById('toast-container');
  const toast = document.createElement('div');
  toast.className = `toast ${type}`;
  toast.innerText = message;
  container.appendChild(toast);
  setTimeout(() => toast.remove(), 4000);
}

// Global API Fetch with Auth support
async function apiFetch(url, options = {}) {
  const token = localStorage.getItem('ladock_auth_token') || '';
  options.headers = options.headers || {};
  if (token) options.headers['x-auth-token'] = token;

  const res = await fetch(url, options);
  if (res.status === 401) {
    const inputToken = prompt('Akses membutuhkan token autentikasi LaDock (default: admin123):');
    if (inputToken) {
      localStorage.setItem('ladock_auth_token', inputToken);
      options.headers['x-auth-token'] = inputToken;
      return fetch(url, options);
    }
  }
  return res;
}

// 1. Cluster Status & Overview
async function fetchStatus() {
  try {
    const res = await apiFetch('/api/status');
    const data = await res.json();
    globalClusterData = data;

    // Update Central DB Banner
    const cdb = data.central_db || {};
    const cdbBadge = document.getElementById('central-db-badge');
    if (cdb.running) {
      cdbBadge.className = 'badge badge-success';
      cdbBadge.innerText = 'ONLINE / READY';
    } else {
      cdbBadge.className = 'badge badge-danger';
      cdbBadge.innerText = 'STOPPED';
    }
    document.getElementById('cdb-name').innerText = cdb.container_name || 'ladock_mysql';
    document.getElementById('cdb-port').innerText = cdb.port || '3310';
    document.getElementById('deploy-db-port').value = cdb.port || '3310';
    document.getElementById('cdb-vol').innerText = cdb.volume_name || 'ladock_db_central_data';
    document.getElementById('cdb-net').innerText = cdb.network || 'ladock_net';

    // Summary Cards
    const summary = data.summary || {};
    document.getElementById('stat-total-containers').innerText = summary.total || 0;
    document.getElementById('stat-running-count').innerText = `${summary.running || 0} aktif`;
    document.getElementById('stat-stopped-count').innerText = `${summary.stopped || 0} berhenti`;

    // CPU & RAM averages
    let totalCpu = 0;
    let cpuCount = 0;
    let memList = [];
    (data.containers || []).forEach(c => {
      const cpuVal = parseFloat(c.stats?.cpu?.replace('%', '') || 0);
      if (!isNaN(cpuVal)) { totalCpu += cpuVal; cpuCount++; }
      if (c.stats?.memory && c.stats.memory !== '0B / 0B') memList.push(c.stats.memory.split('/')[0].trim());
    });
    const avgCpu = cpuCount > 0 ? (totalCpu / cpuCount).toFixed(1) : '0.0';
    document.getElementById('stat-avg-cpu').innerText = `${avgCpu}%`;
    document.getElementById('stat-cpu-bar').style.width = `${Math.min(totalCpu, 100)}%`;
    document.getElementById('stat-total-mem').innerText = `${memList.length} containers`;
    document.getElementById('stat-mem-detail').innerText = memList.slice(0, 3).join(', ') || 'Idle';

    // Update Global Indicator Pill
    const pill = document.getElementById('global-status-pill');
    const pillText = document.getElementById('global-status-text');
    if (summary.running > 0) {
      pillText.innerText = `${summary.running} Container Berjalan`;
      pill.querySelector('.status-dot').className = 'status-dot online';
    } else {
      pillText.innerText = 'Semua Container Berhenti';
      pill.querySelector('.status-dot').className = 'status-dot offline';
    }

    renderQuickLinks(data.containers || []);

    // Render Container Table
    renderContainersTable(data.containers || []);
  } catch (err) {
    console.error('Fetch status error:', err);
  }
}

const invalidWebServiceUrls = new Set();

function getWebServiceUrl(service) {
  try {
    const url = new URL(service.web_url, window.location.origin);
    if (url.protocol !== 'http:' && url.protocol !== 'https:') {
      throw new TypeError('Only HTTP and HTTPS service URLs are supported.');
    }
    return url;
  } catch (err) {
    const key = `${service.name || ''}:${service.web_url || ''}`;
    if (!invalidWebServiceUrls.has(key)) {
      invalidWebServiceUrls.add(key);
      console.warn(`Skipping invalid web service URL for ${service.name || 'unnamed service'}.`, err);
    }
    return null;
  }
}

function renderQuickLinks(containers) {
  const linksContainer = document.getElementById('quick-links-container');
  const searchInput = document.getElementById('filter-service-input');
  const count = document.getElementById('quick-links-count');
  const emptyState = document.getElementById('quick-links-empty');
  if (!linksContainer) return;

  const services = containers
    .filter(service => service && typeof service.web_url === 'string' && service.web_url.trim())
    .map(service => ({
      name: typeof service.name === 'string' && service.name.trim() ? service.name.trim() : 'Layanan tanpa nama',
      url: getWebServiceUrl(service)
    }))
    .filter(service => service.url)
    .sort((a, b) => a.name.localeCompare(b.name, 'id', { sensitivity: 'base' }));
  const query = (searchInput?.value || '').trim().toLocaleLowerCase();
  const filteredServices = services.filter(service => {
    const searchableText = `${service.name} ${service.url.href} ${service.url.host} ${service.url.port}`.toLocaleLowerCase();
    return searchableText.includes(query);
  });

  linksContainer.replaceChildren();
  filteredServices.forEach(service => {
    const card = document.createElement('article');
    card.className = 'service-link-card';
    card.setAttribute('role', 'listitem');

    const heading = document.createElement('div');
    heading.className = 'service-link-heading';

    const name = document.createElement('h3');
    name.className = 'service-link-name';
    name.textContent = service.name;
    heading.appendChild(name);

    if (service.url.port) {
      const port = document.createElement('span');
      port.className = 'service-link-port';
      port.textContent = `Port ${service.url.port}`;
      heading.appendChild(port);
    }

    const address = document.createElement('p');
    address.className = 'service-link-address';
    address.textContent = service.url.href;

    const openLink = document.createElement('a');
    openLink.className = 'service-open-link';
    openLink.href = service.url.href;
    openLink.target = '_blank';
    openLink.rel = 'noopener noreferrer';
    openLink.setAttribute('aria-label', `Buka ${service.name} di tab baru`);
    openLink.append('Buka layanan ');
    const externalIcon = document.createElement('span');
    externalIcon.setAttribute('aria-hidden', 'true');
    externalIcon.textContent = '↗';
    openLink.appendChild(externalIcon);

    card.append(heading, address, openLink);
    linksContainer.appendChild(card);
  });

  if (count) {
    count.textContent = query
      ? `${filteredServices.length} dari ${services.length} layanan`
      : `${services.length} layanan`;
    count.hidden = services.length === 0;
  }

  if (emptyState) {
    emptyState.textContent = services.length === 0
      ? 'Belum ada container dengan port web yang terdeteksi.'
      : 'Tidak ada layanan yang cocok. Coba nama, alamat, atau port lain.';
    emptyState.hidden = filteredServices.length > 0;
  }
}

function renderContainersTable(containers) {
  const tbody = document.getElementById('containers-tbody');
  const filter = (document.getElementById('filter-container-input')?.value || '').toLowerCase();
  tbody.innerHTML = '';

  const filtered = containers.filter(c => c.name.toLowerCase().includes(filter) || (c.image || '').toLowerCase().includes(filter));
  if (filtered.length === 0) {
    tbody.innerHTML = '<tr><td colspan="6" class="text-center">Tidak ada container ditemukan.</td></tr>';
    return;
  }

  filtered.forEach(c => {
    const tr = document.createElement('tr');
    const portStr = (c.ports || []).map(p => `:${p.host_port}->${p.container_port}`).join(', ') || '-';
    tr.innerHTML = `
      <td><strong>${c.name}</strong></td>
      <td><span class="badge badge-subtle">${c.image || '-'}</span></td>
      <td><span class="status-pill ${c.is_running ? 'online' : 'offline'}">${c.state}</span></td>
      <td><code>${portStr}</code></td>
      <td><small>CPU: ${c.stats?.cpu || '-'} | RAM: ${c.stats?.memory || '-'}</small></td>
      <td>
        <button class="btn-sm btn-outline" onclick="containerAction('${c.name}', '${c.is_running ? 'restart' : 'start'}')">${c.is_running ? 'Restart' : 'Start'}</button>
        ${c.is_running ? `<button class="btn-sm btn-outline text-danger" onclick="containerAction('${c.name}', 'stop')">Stop</button>` : ''}
      </td>
    `;
    tbody.appendChild(tr);
  });
}

document.getElementById('filter-container-input')?.addEventListener('input', () => {
  if (globalClusterData) renderContainersTable(globalClusterData.containers || []);
});

document.getElementById('filter-service-input')?.addEventListener('input', () => {
  if (globalClusterData) renderQuickLinks(globalClusterData.containers || []);
});

async function containerAction(name, action) {
  try {
    const res = await apiFetch('/api/container/action', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name, action })
    });
    const d = await res.json();
    if (d.success) {
      showToast(d.message, 'success');
      fetchStatus();
    } else {
      showToast(d.error || 'Gagal menjalankan aksi', 'error');
    }
  } catch (e) {
    showToast(e.message, 'error');
  }
}

// 2. Deploy Hub
async function handleFileUpload(event) {
  const files = Array.from(event.target.files || []);
  if (!files.length) return;
  event.target.value = '';

  const statusText = document.getElementById('upload-status-text');
  const uploadedFiles = [];
  const uploadErrors = [];

  for (let index = 0; index < files.length; index += 1) {
    const file = files[index];
    statusText.innerText = `Mengupload ${index + 1}/${files.length}: ${file.name}...`;
    const formData = new FormData();
    formData.append('archive', file);

    try {
      const res = await apiFetch('/api/upload', {
        method: 'POST',
        body: formData
      });
      const data = await res.json();
      if (!res.ok || !data.success || !data.file?.path) {
        throw new Error(data.error || `Upload gagal (HTTP ${res.status}).`);
      }
      uploadedFiles.push(data.file);
    } catch (error) {
      uploadErrors.push(`${file.name}: ${error.message}`);
    }
  }

  const archivePathField = document.getElementById('deploy-archive-path');
  const existingPaths = archivePathField.value.split(/\r?\n/).map(path => path.trim()).filter(Boolean);
  archivePathField.value = [...existingPaths, ...uploadedFiles.map(file => file.path)].join('\n');

  const uploadedNames = uploadedFiles.map(file =>
    `${file.filename} (${(file.size / 1024 / 1024).toFixed(2)} MB)`
  );
  statusText.innerText = uploadedFiles.length
    ? `✓ Terupload: ${uploadedNames.join(', ')}${uploadErrors.length ? `\n❌ Gagal: ${uploadErrors.join('; ')}` : ''}`
    : `❌ Upload gagal: ${uploadErrors.join('; ')}`;
  if (uploadErrors.length) {
    showToast(`${uploadedFiles.length} arsip berhasil diupload, ${uploadErrors.length} gagal.`, 'error');
  } else {
    showToast(`${uploadedFiles.length} arsip berhasil diupload ke server!`, 'success');
  }
}

async function checkDeployPort() {
  const input = document.getElementById('deploy-http-port');
  const status = document.getElementById('deploy-port-status');
  const button = document.getElementById('btn-check-port');
  const requestedPort = input.value.trim();
  const query = requestedPort ? `?start=${encodeURIComponent(requestedPort)}` : '';
  button.disabled = true;
  status.innerText = 'Memeriksa port yang tersedia...';

  try {
    const res = await apiFetch(`/api/ports/available${query}`);
    const data = await res.json();
    if (!res.ok || !data.ports?.length) throw new Error(data.error || 'Port kosong tidak ditemukan.');

    const selectedPort = data.ports[0];
    input.value = selectedPort;
    status.innerText = data.skipped?.length
      ? `Port ${data.skipped.join(', ')} terpakai/dikecualikan; port kosong berikutnya: ${selectedPort}.`
      : `Port ${selectedPort} tersedia.`;
    showToast(`Port ${selectedPort} tersedia.`, 'success');
  } catch (err) {
    status.innerText = `Pengecekan port gagal: ${err.message}`;
    showToast(err.message, 'error');
  } finally {
    button.disabled = false;
  }
}

async function handleDeploySubmit(event) {
  event.preventDefault();
  const archivePaths = document.getElementById('deploy-archive-path').value
    .split(/\r?\n/)
    .map(archivePath => archivePath.trim())
    .filter(Boolean);
  const projectPaths = document.getElementById('deploy-project-path').value
    .split(/\r?\n/)
    .map(projectPath => projectPath.trim())
    .filter(Boolean);
  const httpPort = document.getElementById('deploy-http-port').value.trim();
  const dbPort = document.getElementById('deploy-db-port').value.trim();
  const phpVer = document.getElementById('deploy-php-ver').value.trim();
  const mode = document.getElementById('deploy-mode').value;
  const memoryLimit = document.getElementById('deploy-memory-limit').value.trim();
  const forceImport = document.getElementById('deploy-force-import').checked;
  const skipImport = document.getElementById('deploy-skip-import').checked;
  const replaceExisting = document.getElementById('deploy-replace-existing').checked;

  if (archivePaths.length && projectPaths.length) {
    showToast('Gunakan path arsip atau path folder, jangan keduanya sekaligus.', 'error');
    return;
  }

  if (replaceExisting && !archivePaths.length) {
    showToast('Opsi backup dan penggantian hanya tersedia untuk deploy arsip.', 'error');
    return;
  }

  if (!archivePaths.length && !projectPaths.length) {
    showToast('Harap masukkan path folder atau upload arsip!', 'error');
    return;
  }

  const deployJobs = archivePaths.length
    ? archivePaths.map(archive => ({ archive }))
    : projectPaths.map(path => ({ path }));
  const options = {
    http_port: httpPort || 'auto',
    db_port: dbPort,
    php_version: phpVer || undefined,
    mode: mode || undefined,
    memory_limit: memoryLimit || undefined,
    force_import: forceImport,
    skip_import: skipImport,
    replace_existing: replaceExisting
  };

  const term = document.getElementById('deploy-live-terminal');
  term.innerText = `[${new Date().toLocaleTimeString()}] Memulai ${deployJobs.length} deployment secara berurutan...\n`;
  setDeployProgress(0, 'Menyiapkan antrean deployment...');
  document.getElementById('btn-submit-deploy').disabled = true;
  showToast(`Memulai antrean ${deployJobs.length} deployment...`, 'info');

  try {
    const res = await apiFetch('/api/deploy', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ ...options, jobs: deployJobs })
    });
    const data = await res.json();
    if (!res.ok || !data.success || !data.deploy_id) {
      throw new Error(data.error || `Permintaan deploy gagal (HTTP ${res.status}).`);
    }

    const succeeded = await new Promise(resolve => startDeployStream(data.deploy_id, resolve));
    showToast(
      succeeded ? 'Antrean deployment berhasil.' : 'Antrean gagal/terhenti. Lanjutkan dari Riwayat Deploy.',
      succeeded ? 'success' : 'error'
    );
  } catch (error) {
    term.innerText += `❌ Gagal memulai antrean: ${error.message}\n`;
    term.scrollTop = term.scrollHeight;
    showToast(error.message, 'error');
  } finally {
    document.getElementById('btn-submit-deploy').disabled = false;
    fetchStatus();
    loadDeployedApps();
    loadDeployHistory();
  }
}

function startDeployStream(deployId, onComplete = null, showCancel = true) {
  if (activeDeployEventSource) activeDeployEventSource.close();

  const term = document.getElementById('deploy-live-terminal');
  const eventSource = new EventSource(`/api/deploy/stream?deployId=${encodeURIComponent(deployId)}`);
  activeDeployEventSource = eventSource;
  activeDeployId = deployId;
  const cancelButton = document.getElementById('btn-cancel-deploy');
  if (cancelButton) {
    cancelButton.hidden = !showCancel;
    cancelButton.disabled = false;
    cancelButton.innerText = 'Batalkan Deploy';
  }
  let completed = false;
  let exitCode = null;
  let batchCurrentJob = 0;
  let batchTotalJobs = 0;
  let latestDeployProgress = 0;

  const finish = (succeeded) => {
    if (completed) return;
    completed = true;
    eventSource.close();
    if (activeDeployEventSource === eventSource) activeDeployEventSource = null;
    if (activeDeployId === deployId) activeDeployId = null;
    if (cancelButton) cancelButton.hidden = true;
    setDeployProgress(
      succeeded ? 100 : latestDeployProgress,
      succeeded ? 'Deployment selesai' : 'Deployment gagal atau terhenti'
    );

    if (onComplete) {
      onComplete(succeeded);
    } else {
      document.getElementById('btn-submit-deploy').disabled = false;
      showToast(succeeded ? 'Deployment selesai!' : 'Deployment gagal.', succeeded ? 'success' : 'error');
      fetchStatus();
      loadDeployedApps();
    }
  };

  eventSource.onmessage = (event) => {
    try {
      const parsed = JSON.parse(event.data);
      if (parsed.message) {
        const jobMatch = parsed.message.match(/\[(\d+)\/(\d+)\]/);
        if (jobMatch) {
          batchCurrentJob = Number(jobMatch[1]);
          batchTotalJobs = Number(jobMatch[2]);
        }
        const progressMatch = parsed.message.match(/\[LADOCK_PROGRESS:(\d+)\|([^\]]*)\]/);
        if (progressMatch) {
          let percent = Number(progressMatch[1]);
          if (batchTotalJobs > 0) {
            percent = ((batchCurrentJob - 1) * 100 + percent) / batchTotalJobs;
          }
          latestDeployProgress = percent;
          setDeployProgress(percent, progressMatch[2]);
        }
        const exitCodeMatch = parsed.message.match(/\[SELESAI\] Exit code: (-?\d+)/);
        if (exitCodeMatch) exitCode = Number(exitCodeMatch[1]);

        if (parsed.message.includes('[STREAM_END]')) {
          finish(exitCode === 0);
        } else {
          term.innerText += parsed.message
            .replace(/\[LADOCK_PROGRESS:\d+\|[^\]]*\]\n?/g, '');
          term.scrollTop = term.scrollHeight;
        }
      }
    } catch (_) {
      term.innerText += event.data + '\n';
    }
  };

  eventSource.onerror = () => {
    term.innerText += `❌ Koneksi streaming deploy ${deployId} terputus.\n`;
    finish(false);
  };
}

function clearDeployLogs() {
  document.getElementById('deploy-live-terminal').innerText = 'Terminal dibersihkan.\n';
}

// 3. Deployed Apps Tab
async function loadDeployedApps() {
  const container = document.getElementById('apps-container');
  try {
    const res = await apiFetch('/api/apps');
    const data = await res.json();
    const apps = data.apps || [];

    document.getElementById('stat-total-projects').innerText = apps.length;
    document.getElementById('stat-project-breakdown').innerText = `${apps.length} project terdaftar`;

    if (apps.length === 0) {
      container.innerHTML = '<div class="text-center" style="grid-column: 1/-1;">Belum ada aplikasi yang di-deploy ke folder target. Gunakan Deploy Hub untuk memulai.</div>';
      return;
    }

    container.innerHTML = '';
    apps.forEach(app => {
      const stack = app.stack || {};
      const card = document.createElement('div');
      card.className = 'app-card';
      card.innerHTML = `
        <div>
          <div class="app-card-title">
            <span class="app-name"><svg class="inline-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><path d="m12 3 8 4.5v9L12 21l-8-4.5v-9L12 3Z"></path><path d="m4.5 7.7 7.5 4.2 7.5-4.2M12 12v9"></path></svg><span data-app-name></span></span>
            <span class="app-state" data-app-state></span>
          </div>
          <div class="app-meta-row">
            <span class="badge-tag badge-lang" data-stack-runtime></span>
            <span class="badge-tag badge-frame" data-stack-framework></span>
            <span class="badge-tag" data-stack-database></span>
          </div>
          <p class="app-path">
            <svg class="inline-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><path d="M3.5 6.5a2 2 0 0 1 2-2h5l2 2h6a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2h-13a2 2 0 0 1-2-2v-11Z"></path></svg><code data-app-path></code>
          </p>
          <div class="app-structure">
            Struktur: <strong>src/</strong>: <span data-has-src></span> | <strong>docker-compose.yml</strong>: <span data-has-compose></span>
          </div>
        </div>
        <div class="card-actions" data-app-actions></div>
      `;

      const stateLabels = {
        running: ['Berjalan', 'running'],
        stopped: ['Berhenti', 'stopped'],
        not_deployed: ['Belum ada container', 'not-deployed'],
        unknown: ['Status tidak diketahui', 'unknown']
      };
      const [stateLabel, stateClass] = stateLabels[app.container_status] || stateLabels.unknown;
      card.querySelector('[data-app-name]').textContent = app.name || 'Aplikasi tanpa nama';
      card.querySelector('[data-app-path]').textContent = app.path || '';
      card.querySelector('[data-stack-runtime]').textContent = `${stack.primary_language || 'PHP'} ${stack.runtime_version || ''}`.trim();
      card.querySelector('[data-stack-framework]').textContent = stack.framework || 'Framework tidak diketahui';
      card.querySelector('[data-stack-database]').textContent = stack.database || 'Database tidak diketahui';
      card.querySelector('[data-has-src]').textContent = app.has_src ? '✓' : '✗';
      card.querySelector('[data-has-compose]').textContent = app.has_compose ? '✓' : '✗';

      const stateBadge = card.querySelector('[data-app-state]');
      stateBadge.classList.add(stateClass);
      stateBadge.textContent = app.container_status === 'running' && app.container_count > 1
        ? `${stateLabel} · ${app.running_container_count}/${app.container_count}`
        : stateLabel;

      const actions = card.querySelector('[data-app-actions]');
      const redeployButton = document.createElement('button');
      redeployButton.type = 'button';
      redeployButton.className = 'btn-sm btn-primary';
      redeployButton.textContent = 'Redeploy';
      redeployButton.addEventListener('click', () => redeployApp(app.path));

      const destroyButton = document.createElement('button');
      destroyButton.type = 'button';
      destroyButton.className = 'btn-sm btn-outline text-danger';
      destroyButton.textContent = 'Hapus Container';
      destroyButton.title = 'Hapus container stack aplikasi saja; source, image, dan data database tetap disimpan.';
      destroyButton.disabled = !app.container_status || app.container_status === 'unknown';
      destroyButton.addEventListener('click', () => destroyApp(app.path, app.name));

      const backupButton = document.createElement('button');
      backupButton.type = 'button';
      backupButton.className = 'btn-sm btn-outline';
      backupButton.textContent = 'Backup DB';
      backupButton.addEventListener('click', () => triggerDbBackup(app.name));

      actions.append(redeployButton, destroyButton, backupButton);
      container.appendChild(card);
    });
  } catch (err) {
    container.innerHTML = `<div class="text-danger">Gagal memuat aplikasi: ${err.message}</div>`;
  }
}

async function redeployApp(appPath) {
  if (!confirm(`Redeploy aplikasi di: ${appPath}?`)) return;
  try {
    const res = await apiFetch('/api/app/action', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ app_path: appPath, action: 'redeploy' })
    });
    const d = await res.json();
    if (d.success) { showToast(d.message, 'success'); fetchStatus(); }
    else showToast(d.error, 'error');
  } catch (e) { showToast(e.message, 'error'); }
}

async function destroyApp(appPath, appName) {
  const confirmed = confirm(
    `Hentikan dan hapus container aplikasi "${appName}"?\n\n` +
    'Network Compose aplikasi ikut dibersihkan. Source dan file deployment, image Docker, dump database, volume, serta database sentral tidak dihapus. ' +
    'Aplikasi tetap terdaftar dan dapat di-deploy ulang.'
  );
  if (!confirmed) return;
  try {
    const res = await apiFetch('/api/app/action', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ app_path: appPath, action: 'destroy' })
    });
    const d = await res.json();
    if (d.success) { showToast(d.message, 'success'); fetchStatus(); loadDeployedApps(); }
    else showToast(d.error, 'error');
  } catch (e) { showToast(e.message, 'error'); }
}

// 4. Database Sentral Tab
async function loadDbFiles() {
  const container = document.getElementById('db-folders-list');
  try {
    const res = await apiFetch('/api/db/list');
    const data = await res.json();
    const folders = data.folders || [];

    if (folders.length === 0) {
      container.innerHTML = '<div class="text-center">Belum ada dump database di folder <code>mysql/db/</code>.</div>';
      return;
    }

    container.innerHTML = '';
    folders.forEach(f => {
      const wrap = document.createElement('div');
      wrap.className = 'db-file-group';
      wrap.innerHTML = `
        <div class="db-file-group-title">
          <svg class="inline-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><path d="M3.5 6.5a2 2 0 0 1 2-2h5l2 2h6a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2h-13a2 2 0 0 1-2-2v-11Z"></path></svg>
          mysql/db/<strong>${f.app_name}</strong>/
        </div>
        <ul class="db-file-list">
          ${f.files.map(file => `<li><svg class="inline-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><path d="M6 3.5h8l4 4v13H6a2 2 0 0 1-2-2v-13a2 2 0 0 1 2-2Z"></path><path d="M14 3.5v5h5"></path></svg><span>${file.name}</span><small>${(file.size / 1024).toFixed(1)} KB</small></li>`).join('')}
        </ul>
      `;
      container.appendChild(wrap);
    });
  } catch (err) {
    container.innerHTML = `<div class="text-danger">Gagal memuat daftar DB: ${err.message}</div>`;
  }
}

async function triggerDbBackup(appNameArg) {
  const appName = appNameArg || document.getElementById('backup-app-name').value.trim();
  if (!appName) return showToast('Masukkan nama aplikasi!', 'error');

  showToast(`Memulai backup database untuk ${appName}...`, 'info');
  try {
    const res = await apiFetch('/api/db/dump', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ app_name: appName })
    });
    const d = await res.json();
    if (d.success) {
      showToast(`Dump ${appName} berhasil disimpan di mysql/db/${appName}/!`, 'success');
      loadDbFiles();
    } else {
      showToast(d.error || 'Backup gagal', 'error');
    }
  } catch (e) { showToast(e.message, 'error'); }
}

async function triggerDbRestore() {
  const appName = document.getElementById('restore-app-name').value.trim();
  if (!appName) return showToast('Masukkan nama aplikasi!', 'error');
  if (!confirm(`Restore database ${appName} dari mysql/db/${appName}/data.sql?`)) return;

  showToast(`Memulai restore database ${appName}...`, 'info');
  try {
    const res = await apiFetch('/api/db/restore', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ app_name: appName })
    });
    const d = await res.json();
    if (d.success) {
      showToast(`Restore ${appName} berhasil!`, 'success');
    } else {
      showToast(d.error || 'Restore gagal', 'error');
    }
  } catch (e) { showToast(e.message, 'error'); }
}

// 5. Config Tab
async function loadConfigData() {
  try {
    const res = await apiFetch('/api/config');
    const data = await res.json();
    document.getElementById('config-json-editor').value = data.config || '';
    document.getElementById('env-editor').value = data.env || '';
  } catch (e) { console.error(e); }
}

async function saveConfig() {
  const newConfig = document.getElementById('config-json-editor').value;
  try {
    const res = await apiFetch('/api/config', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ config: newConfig })
    });
    const d = await res.json();
    if (d.success) showToast('config.json berhasil disimpan!', 'success');
    else showToast(d.error, 'error');
  } catch (e) { showToast(e.message, 'error'); }
}

async function saveEnv() {
  const newEnv = document.getElementById('env-editor').value;
  try {
    const res = await apiFetch('/api/config', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ env: newEnv })
    });
    const d = await res.json();
    if (d.success) showToast('.ladock_db.env berhasil disimpan!', 'success');
    else showToast(d.error, 'error');
  } catch (e) { showToast(e.message, 'error'); }
}

async function loadSummariesData() {
  try {
    const res = await apiFetch('/api/summaries');
    const data = await res.json();
    document.getElementById('summaries-preview').innerText = JSON.stringify(data, null, 2);
  } catch (e) { console.error(e); }
}

// 6. Logs & Riwayat Tab
function loadContainerSelect() {
  const sel = document.getElementById('log-container-select');
  sel.innerHTML = '<option value="">-- Pilih Container --</option>';
  if (globalClusterData && globalClusterData.containers) {
    globalClusterData.containers.forEach(c => {
      const opt = document.createElement('option');
      opt.value = c.name;
      opt.innerText = `${c.name} (${c.state})`;
      sel.appendChild(opt);
    });
  }
}

function startContainerLogStream() {
  const cName = document.getElementById('log-container-select').value;
  const pre = document.getElementById('live-container-logs');
  if (!cName) { pre.innerText = 'Pilih container untuk melihat streaming logs...'; return; }

  if (activeLogEventSource) activeLogEventSource.close();
  pre.innerText = `Menghubungkan ke logs container ${cName}...\n`;

  activeLogEventSource = new EventSource(`/api/logs/stream?container=${cName}&tail=100`);
  activeLogEventSource.onmessage = (event) => {
    try {
      const parsed = JSON.parse(event.data);
      if (parsed.log) {
        pre.innerText += parsed.log;
        pre.scrollTop = pre.scrollHeight;
      }
    } catch (_) {
      pre.innerText += event.data + '\n';
    }
  };
}

function filterLogs() {
  const q = document.getElementById('log-search-input').value.toLowerCase();
  const pre = document.getElementById('live-container-logs');
  const lines = pre.innerText.split('\n');
  if (!q) return;
  // Visual search feedback can be extended
}

function downloadSelectedLog() {
  const cName = document.getElementById('log-container-select').value;
  if (!cName) return showToast('Pilih container terlebih dahulu', 'error');
  window.open(`/api/logs/download?container=${cName}`, '_blank');
}

async function loadDeployHistory() {
  const tbody = document.getElementById('deploy-history-tbody');
  try {
    const res = await fetch('/api/deploy/history');
    const d = await res.json();
    const history = d.history || [];

    if (history.length === 0) {
      tbody.innerHTML = '<tr><td colspan="4" class="text-center">Belum ada riwayat deployment.</td></tr>';
      return;
    }

    tbody.innerHTML = '';
    history.forEach(h => {
      const tr = document.createElement('tr');
      const resumeButton = h.resumable
        ? `<button class="btn-sm btn-primary" onclick="resumeDeployQueue('${h.id}')">Lanjutkan</button>`
        : '';
      const cancelButton = h.cancellable
        ? `<button class="btn-sm btn-outline text-danger" onclick="cancelDeployQueue('${h.id}')">Batalkan</button>`
        : '';
      tr.innerHTML = `
        <td><small>${new Date(h.started_at).toLocaleTimeString()}</small></td>
        <td><code>${h.args || 'deploy'}</code></td>
        <td><span class="badge ${h.status === 'success' ? 'badge-success' : h.status === 'running' ? 'badge-warning' : 'badge-danger'}">${h.status}</span></td>
        <td><button class="btn-sm btn-outline" onclick="viewHistoricalLog('${h.id}')">Lihat Log</button> ${cancelButton} ${resumeButton}</td>
      `;
      tbody.appendChild(tr);
    });
  } catch (e) { console.error(e); }
}

async function cancelCurrentDeployment() {
  if (!activeDeployId) return;
  const button = document.getElementById('btn-cancel-deploy');
  if (button) {
    button.disabled = true;
    button.innerText = 'Membatalkan...';
  }
  await cancelDeployQueue(activeDeployId);
}

async function cancelDeployQueue(deployId) {
  try {
    const res = await apiFetch('/api/deploy/cancel', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ deploy_id: deployId })
    });
    const data = await res.json();
    if (!res.ok || !data.success) {
      throw new Error(data.error || `Pembatalan gagal (HTTP ${res.status}).`);
    }
    showToast('Pembatalan deployment diminta. Checkpoint yang selesai tetap tersimpan.', 'info');
  } catch (error) {
    const button = document.getElementById('btn-cancel-deploy');
    if (button && activeDeployId === deployId) {
      button.disabled = false;
      button.innerText = 'Batalkan Deploy';
    }
    showToast(error.message, 'error');
  } finally {
    loadDeployHistory();
  }
}

async function resumeDeployQueue(deployId) {
  switchTab('tab-deploy');
  const term = document.getElementById('deploy-live-terminal');
  term.innerText = `Melanjutkan checkpoint ${deployId}...\n`;
  try {
    const res = await apiFetch('/api/deploy/resume', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ deploy_id: deployId })
    });
    const data = await res.json();
    if (!res.ok || !data.success || !data.deploy_id) {
      throw new Error(data.error || `Resume gagal (HTTP ${res.status}).`);
    }
    const succeeded = await new Promise(resolve => startDeployStream(data.deploy_id, resolve));
    showToast(
      succeeded ? 'Checkpoint deployment berhasil diselesaikan.' : 'Deployment masih gagal/terhenti.',
      succeeded ? 'success' : 'error'
    );
  } catch (error) {
    term.innerText += `❌ ${error.message}\n`;
    showToast(error.message, 'error');
  } finally {
    loadDeployHistory();
    fetchStatus();
    loadDeployedApps();
  }
}

function viewHistoricalLog(deployId) {
  switchTab('tab-deploy');
  startDeployStream(deployId, null, false);
}

// Inisialisasi & Polling Interval
document.getElementById('btn-manual-refresh')?.addEventListener('click', () => {
  fetchStatus();
  loadDeployedApps();
});

fetchStatus();
loadDeployedApps();
checkDeployPort();
setInterval(fetchStatus, 5000);
