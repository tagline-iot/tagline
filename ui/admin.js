'use strict';

const $ = (selector) => document.querySelector(selector);
const tenantList = $('#tenants');
const inventory = $('#inventory');
let selectedTenant = null;

async function api(url, options = {}) {
  const response = await fetch(url, { credentials: 'same-origin', ...options });
  const body = await response.text();
  let data;
  try { data = body ? JSON.parse(body) : {}; } catch { data = { message: body }; }
  if (!response.ok) throw new Error(data.message || data.error || `Request failed (${response.status})`);
  return data;
}

function showError(error) {
  const notice = $('#notice');
  notice.textContent = error.message.includes('401') ? 'Sign in with platform administrator credentials to use tenant management.' : error.message;
  notice.hidden = false;
}

function rows(data) {
  if (Array.isArray(data)) return data;
  for (const value of Object.values(data || {})) if (Array.isArray(value)) return value;
  return [];
}

function identity(item) {
  return item.tenant_id || item.tenantId || item.id || item.name || item.dev_eui || item.devEui || item.gateway_id || item.gatewayId || 'Unnamed';
}

async function loadTenants() {
  try {
    const data = await api('/api/lns/tenants');
    const tenants = rows(data);
    $('#tenant-count').textContent = String(tenants.length);
    tenantList.replaceChildren();
    if (!tenants.length) {
      tenantList.innerHTML = '<div class="empty">No tenants found.</div>';
      return;
    }
    for (const tenant of tenants) {
      const name = identity(tenant);
      const button = document.createElement('button');
      button.className = `tenant${name === selectedTenant ? ' active' : ''}`;
      button.innerHTML = '<span class="tenant-mark"></span><span class="tenant-name"></span><span class="chev">›</span>';
      button.querySelector('.tenant-name').textContent = name;
      button.addEventListener('click', () => selectTenant(name));
      tenantList.append(button);
    }
    if (!selectedTenant) selectTenant(identity(tenants[0]));
  } catch (error) { showError(error); tenantList.innerHTML = '<div class="empty">Tenant list is unavailable.</div>'; }
}

async function selectTenant(name) {
  selectedTenant = name;
  $('#selected-title').textContent = name;
  for (const button of tenantList.querySelectorAll('.tenant')) button.classList.toggle('active', button.querySelector('.tenant-name').textContent === name);
  inventory.innerHTML = '<div class="empty">Loading inventory…</div>';
  try {
    const safeTenant = encodeURIComponent(name);
    const [gateways, devices] = await Promise.all([
      api(`/api/lns/tenants/${safeTenant}/gateways`),
      api(`/api/lns/tenants/${safeTenant}/devices`),
    ]);
    inventory.replaceChildren(renderBox('Gateways', rows(gateways)), renderBox('Devices', rows(devices)));
  } catch (error) { inventory.innerHTML = `<div class="empty">${escapeHtml(error.message)}</div>`; }
}

function renderBox(title, items) {
  const box = document.createElement('section'); box.className = 'inventory-box';
  const heading = document.createElement('h3'); heading.textContent = `${title} · ${items.length}`; box.append(heading);
  if (!items.length) { const empty = document.createElement('div'); empty.className = 'inventory-item'; empty.textContent = `No ${title.toLowerCase()} registered`; box.append(empty); }
  for (const item of items) {
    const row = document.createElement('div'); row.className = 'inventory-item';
    row.textContent = typeof item === 'string' ? item : identity(item);
    box.append(row);
  }
  return box;
}

function escapeHtml(text) { return String(text).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]); }

$('#refresh').addEventListener('click', () => { $('#notice').hidden = true; loadTenants(); });

$('#migration-form').addEventListener('submit', async (event) => {
  event.preventDefault();
  const button = $('#stage-button');
  button.disabled = true; button.textContent = 'Validating…'; $('#notice').hidden = true;
  const job = $('#job'); job.hidden = true;
  try {
    const data = await api('/api/lns/migrations', { method: 'POST', body: new FormData(event.currentTarget) });
    job.hidden = false;
    job.innerHTML = `<strong>Migration staged · ${escapeHtml(data.id)}</strong><br>Validation passed. Review the import and start it when ready.<br><button class="run-button" type="button">Start migration</button>`;
    job.querySelector('.run-button').addEventListener('click', () => runMigration(data.id));
  } catch (error) { showError(error); }
  finally { button.disabled = false; button.textContent = 'Validate and stage'; }
});

async function runMigration(id) {
  const job = $('#job');
  const button = job.querySelector('.run-button');
  button.disabled = true; button.textContent = 'Starting…';
  try {
    await api(`/api/lns/migrations/${encodeURIComponent(id)}/run`, { method: 'POST' });
    job.innerHTML = `<strong>Migration running · ${escapeHtml(id)}</strong><br>Tenant, gateway and device records are being imported. This page will refresh the tenant list in a moment.`;
    window.setTimeout(loadTenants, 2000);
  } catch (error) { showError(error); button.disabled = false; button.textContent = 'Retry start'; }
}

loadTenants();
