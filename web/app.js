(() => {
  const CSV_HEADERS = [
    'VMName',
    'vCenter',
    'Cluster',
    'Datastore',
    'Folder',
    'Template',
    'CustomizationSpec',
    'vCPU',
    'MemoryGB',
    'DiskFormat',
    'ExtraDiskGB',
    'PortGroup',
    'IPAddress',
    'SubnetMask',
    'Gateway',
    'DNS',
    'BackupTag',
    'EnvironmentTag',
    'CriticalityTag',
    'PowerOn',
    'Notes'
  ];

  let appConfig = null;
  let buildQueue = [];
  let serverMode = false;

  const el = (id) => document.getElementById(id);

  function showAlert(message, type = 'error') {
    const banner = el('alertBanner');
    banner.textContent = message;
    banner.className = `alert alert-${type}`;
    banner.classList.remove('hidden');
  }

  function clearAlert() {
    el('alertBanner').classList.add('hidden');
  }

  function setOptions(selectEl, items, { valueKey = 'name', labelKey = 'label', includeBlank = false, blankLabel = '-- Select --' } = {}) {
    selectEl.innerHTML = '';
    if (includeBlank) {
      const opt = document.createElement('option');
      opt.value = '';
      opt.textContent = blankLabel;
      selectEl.appendChild(opt);
    }

    (items || []).forEach((item) => {
      const opt = document.createElement('option');
      if (typeof item === 'string') {
        opt.value = item;
        opt.textContent = item;
      } else {
        opt.value = item[valueKey] ?? '';
        opt.textContent = item[labelKey] || item[valueKey] || '';
      }
      selectEl.appendChild(opt);
    });
  }

  function cidrToNetmask(subnetStr) {
    if (!subnetStr || !subnetStr.includes('/')) return '';
    const prefix = parseInt(subnetStr.split('/')[1], 10);
    if (Number.isNaN(prefix) || prefix < 0 || prefix > 32) return '';
    if (prefix === 0) return '0.0.0.0';
    const mask = (~0 << (32 - prefix)) >>> 0;
    return [
      (mask >>> 24) & 255,
      (mask >>> 16) & 255,
      (mask >>> 8) & 255,
      mask & 255
    ].join('.');
  }

  function getSelectedVCenterObj() {
    if (!appConfig || !appConfig.vCenters) return null;
    const selectedName = el('vCenter').value;
    return appConfig.vCenters.find((vc) => vc.name === selectedName) || null;
  }

  function updateVCenterDependentDropdowns() {
    const vc = getSelectedVCenterObj();
    if (!vc) return;

    setOptions(el('cluster'), vc.clusters || []);
    setOptions(el('datastore'), vc.datastores || []);
    setOptions(el('folder'), vc.folders || [], { includeBlank: true, blankLabel: '-- Root VM Folder --' });
    setOptions(el('portGroup'), vc.portGroups || [], { valueKey: 'name', labelKey: 'label' });
    applyPortGroupDefaults();
  }

  function applyPortGroupDefaults() {
    const vc = getSelectedVCenterObj();
    if (!vc) return;
    const pgName = el('portGroup').value;
    const pg = (vc.portGroups || []).find((p) => p.name === pgName);
    if (!pg) return;

    if (pg.subnet) {
      el('subnetMask').value = cidrToNetmask(pg.subnet) || pg.subnet;
    }
    if (pg.gateway) {
      el('gateway').value = pg.gateway;
    }
    if (Array.isArray(pg.dnsServers) && pg.dnsServers.length > 0) {
      el('dns').value = pg.dnsServers.join(';');
    }
  }

  function applyTemplateDefaults() {
    if (!appConfig || !appConfig.templates) return;
    const tmplName = el('template').value;
    const tmpl = appConfig.templates.find((t) => t.name === tmplName);
    if (!tmpl) return;

    if (tmpl.defaultCustomizationSpec) {
      el('customizationSpec').value = tmpl.defaultCustomizationSpec;
    }
    if (tmpl.minCpu && parseInt(el('vCpu').value, 10) < tmpl.minCpu) {
      el('vCpu').value = tmpl.minCpu;
    }
    if (tmpl.minMemoryGB && parseInt(el('memoryGB').value, 10) < tmpl.minMemoryGB) {
      el('memoryGB').value = tmpl.minMemoryGB;
    }
    if (typeof tmpl.defaultExtraDiskGB === 'number') {
      el('extraDiskGB').value = tmpl.defaultExtraDiskGB;
    }
  }

  function applySizingPreset() {
    if (!appConfig || !appConfig.sizingPresets) return;
    const label = el('sizingPreset').value;
    const preset = appConfig.sizingPresets.find((p) => p.label === label);
    if (!preset) return;
    if (preset.vCpu) el('vCpu').value = preset.vCpu;
    if (preset.memoryGB) el('memoryGB').value = preset.memoryGB;
  }

  function populateFormFromConfig(config) {
    appConfig = config;

    setOptions(el('vCenter'), config.vCenters || [], { valueKey: 'name', labelKey: 'label' });
    setOptions(el('template'), config.templates || [], { valueKey: 'name', labelKey: 'label' });
    setOptions(el('customizationSpec'), config.customizationSpecs || [], {
      valueKey: 'name',
      labelKey: 'label',
      includeBlank: true,
      blankLabel: '-- None --'
    });
    setOptions(el('sizingPreset'), config.sizingPresets || [], { valueKey: 'label', labelKey: 'label' });
    setOptions(el('diskFormat'), config.diskFormats || ['Thin', 'Thick', 'EagerZeroedThick']);

    const tags = config.tagCategories || {};
    if (tags.backup) {
      setOptions(el('backupTag'), tags.backup.tags || [], {
        valueKey: 'name',
        labelKey: 'label',
        includeBlank: !tags.backup.required,
        blankLabel: '-- None --'
      });
      el('backupReqMark').classList.toggle('hidden', !tags.backup.required);
    }
    if (tags.environment) {
      setOptions(el('environmentTag'), tags.environment.tags || [], {
        valueKey: 'name',
        labelKey: 'label',
        includeBlank: !tags.environment.required,
        blankLabel: '-- None --'
      });
      el('envReqMark').classList.toggle('hidden', !tags.environment.required);
    }
    if (tags.criticality) {
      setOptions(el('criticalityTag'), tags.criticality.tags || [], {
        valueKey: 'name',
        labelKey: 'label',
        includeBlank: !tags.criticality.required,
        blankLabel: '-- Optional --'
      });
    }

    if (config.defaults) {
      el('vCpu').value = config.defaults.vCpu ?? 2;
      el('memoryGB').value = config.defaults.memoryGB ?? 8;
      if (config.defaults.diskFormat) el('diskFormat').value = config.defaults.diskFormat;
      el('powerOn').value = config.defaults.powerOnAfterBuild === false ? 'false' : 'true';
    }

    updateVCenterDependentDropdowns();
    applyTemplateDefaults();

    el('configStatus').textContent = 'Config loaded';
    el('configStatus').className = 'status-pill status-ok';
    clearAlert();
  }

  function isValidIPv4(ip) {
    const parts = ip.split('.');
    if (parts.length !== 4) return false;
    return parts.every((p) => /^\d{1,3}$/.test(p) && Number(p) >= 0 && Number(p) <= 255);
  }

  function validateRow(row) {
    if (!row.VMName) return 'VM Name is required.';
    if (!/^[a-zA-Z0-9._-]+$/.test(row.VMName)) {
      return 'VM Name may only contain letters, numbers, hyphens, underscores, and periods.';
    }
    if (buildQueue.some((item) => item.VMName.toLowerCase() === row.VMName.toLowerCase())) {
      return `VM '${row.VMName}' is already in the build queue.`;
    }
    if (!row.vCenter || !row.Cluster || !row.Datastore || !row.Template || !row.PortGroup) {
      return 'vCenter, Cluster, Datastore, Template, and Port Group are all required.';
    }
    if (appConfig?.tagCategories?.backup?.required && !row.BackupTag) {
      return 'A Backup Policy Tag is required.';
    }
    if (appConfig?.tagCategories?.environment?.required && !row.EnvironmentTag) {
      return 'An Environment Tag is required.';
    }
    if (row.IPAddress && row.IPAddress.toUpperCase() !== 'DHCP') {
      if (!isValidIPv4(row.IPAddress)) {
        return `Invalid IPv4 address: '${row.IPAddress}'. Leave blank or enter 'DHCP' for DHCP.`;
      }
      if (!row.SubnetMask) {
        return 'Subnet Mask / CIDR is required when specifying a static IP address.';
      }
    }
    return null;
  }

  function collectFormRow() {
    return {
      VMName: el('vmName').value.trim(),
      vCenter: el('vCenter').value,
      Cluster: el('cluster').value,
      Datastore: el('datastore').value,
      Folder: el('folder').value,
      Template: el('template').value,
      CustomizationSpec: el('customizationSpec').value,
      vCPU: Number(el('vCpu').value),
      MemoryGB: Number(el('memoryGB').value),
      DiskFormat: el('diskFormat').value,
      ExtraDiskGB: Number(el('extraDiskGB').value || 0),
      PortGroup: el('portGroup').value,
      IPAddress: el('ipAddress').value.trim(),
      SubnetMask: el('subnetMask').value.trim(),
      Gateway: el('gateway').value.trim(),
      DNS: el('dns').value.trim(),
      BackupTag: el('backupTag').value,
      EnvironmentTag: el('environmentTag').value,
      CriticalityTag: el('criticalityTag').value,
      PowerOn: el('powerOn').value,
      Notes: el('notes').value.trim()
    };
  }

  function incrementName(name) {
    const match = name.match(/^(.*?)(\d+)$/);
    if (!match) return `${name}-02`;
    const prefix = match[1];
    const numStr = match[2];
    const next = String(Number(numStr) + 1).padStart(numStr.length, '0');
    return `${prefix}${next}`;
  }

  function incrementIP(ip) {
    if (!isValidIPv4(ip)) return '';
    const parts = ip.split('.').map(Number);
    if (parts[3] < 254) {
      parts[3] += 1;
      return parts.join('.');
    }
    return ip;
  }

  function renderQueue() {
    const tbody = el('queueBody');
    el('queueCount').textContent = String(buildQueue.length);

    const hasRows = buildQueue.length > 0;
    el('clearQueueBtn').disabled = !hasRows;
    el('previewCsvBtn').disabled = !hasRows;
    el('downloadCsvBtn').disabled = !hasRows;
    el('sendToQueueBtn').disabled = !hasRows;

    if (!hasRows) {
      tbody.innerHTML = '<tr class="empty-row"><td colspan="7">No VMs queued yet. Fill out the form above and click <strong>+ Add VM to Build Queue</strong>.</td></tr>';
      return;
    }

    tbody.innerHTML = '';
    buildQueue.forEach((row, idx) => {
      const tr = document.createElement('tr');
      tr.innerHTML = `
        <td><strong>${escapeHtml(row.VMName)}</strong><span class="cell-sub">${escapeHtml(row.Folder || 'Root')}</span></td>
        <td>${escapeHtml(row.vCenter)}<span class="cell-sub">${escapeHtml(row.Cluster)} / ${escapeHtml(row.Datastore)}</span></td>
        <td>${escapeHtml(row.Template)}<span class="cell-sub">${escapeHtml(row.CustomizationSpec || 'No Spec')}</span></td>
        <td>${row.vCPU} vCPU / ${row.MemoryGB} GB<span class="cell-sub">${escapeHtml(row.DiskFormat)}${row.ExtraDiskGB > 0 ? ` + ${row.ExtraDiskGB}GB` : ''}</span></td>
        <td>${escapeHtml(row.PortGroup)}<span class="cell-sub">${escapeHtml(row.IPAddress || 'DHCP')}</span></td>
        <td>
          ${row.BackupTag ? `<span class="tag-badge">${escapeHtml(row.BackupTag)}</span>` : ''}
          ${row.EnvironmentTag ? `<span class="tag-badge">${escapeHtml(row.EnvironmentTag)}</span>` : ''}
          ${row.CriticalityTag ? `<span class="tag-badge">${escapeHtml(row.CriticalityTag)}</span>` : ''}
        </td>
        <td>
          <div class="row-actions">
            <button type="button" class="btn btn-secondary btn-sm" data-action="clone" data-idx="${idx}">Clone +1</button>
            <button type="button" class="btn btn-danger-outline btn-sm" data-action="remove" data-idx="${idx}">Remove</button>
          </div>
        </td>
      `;
      tbody.appendChild(tr);
    });
  }

  function escapeHtml(str) {
    return String(str ?? '')
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
  }

  function escapeCsvCell(val) {
    const str = String(val ?? '');
    if (/[",\r\n]/.test(str)) {
      return `"${str.replaceAll('"', '""')}"`;
    }
    return str;
  }

  function buildCsvString() {
    const lines = [CSV_HEADERS.join(',')];
    buildQueue.forEach((row) => {
      const vals = CSV_HEADERS.map((col) => escapeCsvCell(row[col]));
      lines.push(vals.join(','));
    });
    return lines.join('\r\n') + '\r\n';
  }

  function getTimestampFilename() {
    const now = new Date();
    const pad = (n) => String(n).padStart(2, '0');
    const rand = (window.crypto && crypto.randomUUID)
      ? crypto.randomUUID().replaceAll('-', '').slice(0, 8)
      : Math.random().toString(16).slice(2, 10);
    return `vm-build-${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}-${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}-${rand}.csv`;
  }

  async function init() {
    el('vCenter').addEventListener('change', updateVCenterDependentDropdowns);
    el('portGroup').addEventListener('change', applyPortGroupDefaults);
    el('template').addEventListener('change', applyTemplateDefaults);
    el('sizingPreset').addEventListener('change', applySizingPreset);

    el('configFileInput').addEventListener('change', async (e) => {
      const file = e.target.files?.[0];
      if (!file) return;
      try {
        const text = await file.text();
        populateFormFromConfig(JSON.parse(text));
      } catch (err) {
        showAlert(`Failed to parse JSON config: ${err.message}`);
      }
    });

    el('vmForm').addEventListener('submit', (e) => {
      e.preventDefault();
      clearAlert();
      if (!appConfig) {
        showAlert('Load a valid vmware-config.json file first.');
        return;
      }
      const row = collectFormRow();
      const err = validateRow(row);
      if (err) {
        showAlert(err);
        return;
      }
      buildQueue.push(row);
      renderQueue();
      showAlert(`Added '${row.VMName}' to the build queue.`, 'success');

      // Auto-increment VM name and IP for rapid multi-VM entry
      el('vmName').value = incrementName(row.VMName);
      if (row.IPAddress && isValidIPv4(row.IPAddress)) {
        el('ipAddress').value = incrementIP(row.IPAddress);
      }
    });

    el('resetBtn').addEventListener('click', () => {
      el('vmName').value = '';
      el('ipAddress').value = '';
      el('notes').value = '';
      if (appConfig) populateFormFromConfig(appConfig);
    });

    el('queueBody').addEventListener('click', (e) => {
      const btn = e.target.closest('button[data-action]');
      if (!btn) return;
      const idx = Number(btn.dataset.idx);
      const action = btn.dataset.action;

      if (action === 'remove') {
        buildQueue.splice(idx, 1);
        renderQueue();
      } else if (action === 'clone') {
        const src = buildQueue[idx];
        let nextName = incrementName(src.VMName);
        while (buildQueue.some((item) => item.VMName.toLowerCase() === nextName.toLowerCase())) {
          nextName = incrementName(nextName);
        }
        const clone = {
          ...src,
          VMName: nextName,
          IPAddress: src.IPAddress && isValidIPv4(src.IPAddress) ? incrementIP(src.IPAddress) : src.IPAddress
        };
        buildQueue.push(clone);
        renderQueue();
      }
    });

    el('clearQueueBtn').addEventListener('click', () => {
      buildQueue = [];
      el('csvPreviewCard').classList.add('hidden');
      renderQueue();
    });

    el('previewCsvBtn').addEventListener('click', () => {
      el('csvPreviewText').textContent = buildCsvString();
      el('csvPreviewCard').classList.remove('hidden');
    });

    el('closePreviewBtn').addEventListener('click', () => {
      el('csvPreviewCard').classList.add('hidden');
    });

    el('downloadCsvBtn').addEventListener('click', () => {
      const csv = buildCsvString();
      const blob = new Blob([csv], { type: 'text/csv;charset=utf-8;' });
      const url = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = url;
      a.download = getTimestampFilename();
      document.body.appendChild(a);
      a.click();
      a.remove();
      URL.revokeObjectURL(url);
    });

    el('sendToQueueBtn').addEventListener('click', async () => {
      clearAlert();
      const filename = getTimestampFilename();
      try {
        const resp = await fetch('/api/queue', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ filename, csv: buildCsvString() })
        });
        const data = await resp.json();
        if (!resp.ok) throw new Error(data.error || 'Failed to save CSV to queue.');
        showAlert(`Saved '${data.filename}' to scheduled builder queue (${data.path}).`, 'success');
      } catch (err) {
        showAlert(`Queue save failed: ${err.message}`);
      }
    });

    // Try loading config from local server endpoint
    try {
      const resp = await fetch('/config/vmware-config.json', { cache: 'no-store' });
      if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
      const config = await resp.json();
      populateFormFromConfig(config);

      // Check if /api/health exists (running under Start-ServerBuilderWeb.ps1)
      try {
        const health = await fetch('/api/health');
        if (health.ok) {
          serverMode = true;
          el('sendToQueueBtn').classList.remove('hidden');
        }
      } catch {
        serverMode = false;
      }
    } catch {
      el('configStatus').textContent = 'Click "Load JSON Config"';
      el('configStatus').className = 'status-pill status-warn';
      showAlert('Could not auto-fetch /config/vmware-config.json (e.g. opened via file://). Use "Load JSON Config" in the top-right or run Start-ServerBuilderWeb.ps1.', 'error');
    }
  }

  document.addEventListener('DOMContentLoaded', init);
})();
