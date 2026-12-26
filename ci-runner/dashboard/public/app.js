(function () {
  'use strict';

  const REFRESH_MS = 5000;
  const state = { paused: false, timer: null, data: null, fetchError: null, loading: false };

  function h(tag, attrs) {
    const el = document.createElement(tag);
    if (attrs) {
      Object.keys(attrs).forEach(function (key) {
        const value = attrs[key];
        if (value === null || value === undefined) return;
        if (key === 'class') {
          el.className = value;
        } else if (key === 'text') {
          el.textContent = value;
        } else {
          el.setAttribute(key, value);
        }
      });
    }
    for (let i = 2; i < arguments.length; i += 1) {
      append(el, arguments[i]);
    }
    return el;
  }

  function append(parent, child) {
    if (child === null || child === undefined) return;
    if (Array.isArray(child)) {
      child.forEach(function (item) { append(parent, item); });
      return;
    }
    if (child instanceof Node) {
      parent.appendChild(child);
      return;
    }
    parent.appendChild(document.createTextNode(String(child)));
  }

  function replace(id, nodes) {
    const target = document.getElementById(id);
    if (!target) return;
    target.replaceChildren();
    append(target, nodes);
  }

  function formatDuration(seconds) {
    if (seconds === null || seconds === undefined || Number.isNaN(Number(seconds))) return '—';
    let s = Math.max(0, Math.round(Number(seconds)));
    const days = Math.floor(s / 86400); s -= days * 86400;
    const hours = Math.floor(s / 3600); s -= hours * 3600;
    const mins = Math.floor(s / 60); s -= mins * 60;
    if (days > 0) return days + 'd ' + hours + 'h';
    if (hours > 0) return hours + 'h ' + mins + 'm';
    if (mins > 0) return mins + 'm ' + s + 's';
    return s + 's';
  }

  function formatBytes(bytes) {
    if (bytes === null || bytes === undefined || Number.isNaN(Number(bytes))) return '—';
    const value = Number(bytes);
    const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
    let n = value;
    let i = 0;
    while (n >= 1024 && i < units.length - 1) { n /= 1024; i += 1; }
    return (i === 0 ? n.toFixed(0) : n.toFixed(1)) + ' ' + units[i];
  }

  function formatPercent(value) {
    if (value === null || value === undefined || Number.isNaN(Number(value))) return '—';
    return Number(value).toFixed(1) + '%';
  }

  function formatTimestamp(iso) {
    if (!iso) return '—';
    const date = new Date(iso);
    if (Number.isNaN(date.getTime())) return String(iso);
    return date.toLocaleString();
  }

  function relativeTime(iso) {
    if (!iso) return '—';
    const date = new Date(iso);
    if (Number.isNaN(date.getTime())) return String(iso);
    const diff = Math.max(0, Math.round((Date.now() - date.getTime()) / 1000));
    if (diff < 60) return diff + 's ago';
    if (diff < 3600) return Math.floor(diff / 60) + 'm ago';
    if (diff < 86400) return Math.floor(diff / 3600) + 'h ago';
    return Math.floor(diff / 86400) + 'd ago';
  }

  function healthBadge(health) {
    const normalized = health || 'unknown';
    const cls = normalized === 'ok' ? 'badge-ok'
      : normalized === 'critical' ? 'badge-critical'
      : normalized === 'warning' ? 'badge-warning' : 'badge-muted';
    return h('span', { class: 'badge ' + cls, text: normalized === 'ok' ? 'healthy' : normalized });
  }

  function severityBadge(severity) {
    const cls = severity === 'critical' ? 'badge-critical'
      : severity === 'warning' ? 'badge-warning'
      : severity === 'info' ? 'badge-info' : 'badge-muted';
    return h('span', { class: 'badge ' + cls, text: severity });
  }

  function badgeFor(kind, value, label) {
    const text = label || value || 'unknown';
    let cls = 'badge-muted';
    if (kind === 'container') {
      cls = value === 'running' ? 'badge-ok' : (value === 'restarting' || value === 'exited' || value === 'dead') ? 'badge-critical' : 'badge-warning';
    } else if (kind === 'dind') {
      cls = value === 'healthy' ? 'badge-ok' : value === 'unhealthy' ? 'badge-critical' : value ? 'badge-warning' : 'badge-muted';
    } else if (kind === 'lifecycle') {
      cls = value === 'idle' ? 'badge-ok' : value === 'busy' ? 'badge-busy'
        : value === 'disconnected' ? 'badge-critical'
        : value === 'starting' ? 'badge-warning' : 'badge-muted';
    } else if (kind === 'github') {
      cls = value === 'online' ? 'badge-ok' : value === 'offline' ? 'badge-critical'
        : value === 'unregistered' ? 'badge-warning' : 'badge-muted';
    }
    return h('span', { class: 'badge ' + cls, text: text });
  }

  function safeGithubLink(url, text) {
    if (typeof url === 'string' && /^https:\/\/github\.com\//.test(url)) {
      return h('a', { href: url, target: '_blank', rel: 'noopener noreferrer', text: text });
    }
    return h('span', { text: text });
  }

  function fact(label, valueNodes) {
    return h('div', { class: 'fact' }, h('dt', { text: label }), h('dd', null, valueNodes));
  }

  function renderSummary(data) {
    const summary = data.summary || {};
    const critical = summary.alerts_critical || 0;
    const warning = summary.alerts_warning || 0;
    const overall = critical > 0 ? 'critical' : warning > 0 ? 'warning' : 'ok';
    const overallText = overall === 'critical' ? 'Critical' : overall === 'warning' ? 'Warning' : 'Healthy';
    const overallDetail = critical + ' critical · ' + warning + ' warning';
    const cards = [
      {
        label: 'Overall',
        value: h('span', { class: 'badge ' + (overall === 'ok' ? 'badge-ok' : overall === 'critical' ? 'badge-critical' : 'badge-warning'), text: overallText }),
        detail: overallDetail
      },
      {
        label: 'Pairs',
        value: (summary.pairs_running || 0) + '/' + (summary.pairs_total || 0),
        detail: 'runner pairs running'
      },
      {
        label: 'Runners',
        value: String(summary.runners_online || 0) + ' online',
        detail: (summary.runners_idle || 0) + ' idle · ' + (summary.runners_busy || 0) + ' busy · ' + (summary.runners_offline || 0) + ' offline'
      },
      {
        label: 'Jobs',
        value: String(summary.active_jobs || 0),
        detail: (summary.queued_jobs || 0) + ' queued (self-hosted)'
      },
      {
        label: 'Apps',
        value: (summary.apps_configured || 0) + '/' + (summary.apps_total || 0),
        detail: 'apps configured'
      }
    ];
    return cards.map(function (card) {
      return h('div', { class: 'summary-card' },
        h('div', { class: 'summary-label', text: card.label }),
        h('div', { class: 'summary-value' }, card.value),
        h('div', { class: 'summary-detail', text: card.detail })
      );
    });
  }

  function renderAlerts(data) {
    const alerts = data.alerts || [];
    const heading = h('h2', { text: 'Alerts (' + alerts.length + ')' });
    if (alerts.length === 0) {
      return [heading, h('p', { class: 'empty-note', text: 'No active alerts.' })];
    }
    const list = h('ul', { class: 'alert-list' }, alerts.map(function (alert) {
      const context = [];
      if (alert.app) context.push(alert.app);
      if (alert.pair !== null && alert.pair !== undefined) context.push('pair ' + alert.pair);
      return h('li', { class: 'alert-item' },
        severityBadge(alert.severity),
        context.length ? h('span', { class: 'alert-context', text: context.join(' · ') }) : null,
        h('span', { class: 'alert-message', text: alert.message })
      );
    }));
    return [heading, list];
  }

  function renderResources(label, stats) {
    if (!stats) return fact(label, '—');
    const rawPercent = stats.mem_percent !== null && stats.mem_percent !== undefined
      ? stats.mem_percent
      : (stats.mem_bytes && stats.mem_limit_bytes ? (stats.mem_bytes / stats.mem_limit_bytes) * 100 : null);
    const percentValue = rawPercent === null || rawPercent === undefined ? 0 : Math.max(0, Math.min(100, Number(rawPercent)));
    const memText = formatBytes(stats.mem_bytes) + ' / ' + formatBytes(stats.mem_limit_bytes);
    return fact(label,
      h('div', null,
        h('div', { class: 'job-meta', text: 'CPU ' + formatPercent(stats.cpu_percent) + ' · Mem ' + memText + ' (' + formatPercent(rawPercent) + ') · PIDs ' + (stats.pids || 0) }),
        h('progress', { max: '100', value: String(percentValue), 'aria-label': label + ' memory usage' })
      )
    );
  }

  function renderPair(pair) {
    const runner = pair.containers ? pair.containers.runner : null;
    const dind = pair.containers ? pair.containers.dind : null;
    const lifecycle = pair.lifecycle || {};
    const github = pair.github;

    const badges = [
      badgeFor('container', runner ? runner.state : 'missing', 'runner: ' + (runner ? runner.state : 'missing')),
      badgeFor('dind', dind ? (dind.health || dind.state) : 'missing', 'dind: ' + (dind ? (dind.health || dind.state) : 'missing')),
      badgeFor('lifecycle', lifecycle.state, 'local: ' + (lifecycle.state || 'unknown')),
      github
        ? badgeFor('github', github.registered === false ? 'unregistered' : github.status, github.registered === false ? 'github: not registered' : 'github: ' + github.status + (github.busy ? ' (busy)' : ''))
        : badgeFor('github', null, 'github: unknown'),
      healthBadge(pair.health)
    ];

    const runnerText = runner
      ? runner.state + (runner.uptime_seconds !== null && runner.uptime_seconds !== undefined ? ' · up ' + formatDuration(runner.uptime_seconds) : '') +
        ' · restarts ' + (runner.restart_count || 0) + (runner.image ? ' · ' + runner.image : '')
      : 'missing';

    const dindText = dind
      ? dind.state + (dind.health ? ' (' + dind.health + ')' : '') +
        (dind.uptime_seconds !== null && dind.uptime_seconds !== undefined ? ' · up ' + formatDuration(dind.uptime_seconds) : '') +
        ' · restarts ' + (dind.restart_count || 0)
      : 'missing';

    let githubText = 'unknown (no GitHub data)';
    if (github) {
      if (github.registered === false) {
        githubText = 'not registered';
      } else {
        githubText = github.status + (github.busy ? ' · busy' : ' · idle') +
          (github.labels && github.labels.length ? ' · ' + github.labels.join(', ') : '');
      }
    }

    const lifecycleText = (lifecycle.state || 'unknown') +
      (lifecycle.last_event ? ' · ' + lifecycle.last_event : '') +
      (lifecycle.last_event_at ? ' · ' + relativeTime(lifecycle.last_event_at) : '') +
      (lifecycle.error ? ' · error: ' + lifecycle.error : '');

    const jobNodes = [];
    if (pair.current_job) {
      const job = pair.current_job;
      jobNodes.push(h('div', { class: 'job-box' },
        h('div', { class: 'job-line' },
          h('span', { class: 'job-name', text: 'Current job: ' + job.name }),
          job.workflow ? h('span', { class: 'job-meta', text: job.workflow }) : null,
          job.head_branch ? h('span', { class: 'job-meta', text: job.head_branch }) : null,
          job.run_number ? h('span', { class: 'job-meta', text: 'run #' + job.run_number }) : null,
          job.html_url ? safeGithubLink(job.html_url, 'view run') : null,
          job.started_at ? h('span', { class: 'job-meta', text: 'started ' + relativeTime(job.started_at) }) : null,
          job.source ? h('span', { class: 'job-meta', text: '(source: ' + job.source + ')' }) : null
        )
      ));
    }

    const recovery = pair.recovery || {};
    const details = [];
    if (lifecycle.last_event || lifecycle.error) {
      details.push(h('details', null,
        h('summary', { text: 'Local lifecycle detail' }),
        h('div', { class: 'log-event' },
          lifecycle.last_event_at ? h('div', { text: formatTimestamp(lifecycle.last_event_at) }) : null,
          lifecycle.last_event ? h('div', { text: lifecycle.last_event }) : null,
          lifecycle.error ? h('div', { text: 'Error: ' + lifecycle.error }) : null
        )
      ));
    }

    return h('div', { class: 'pair pair-' + (pair.health || 'ok') },
      h('div', { class: 'pair-head' },
        h('span', { class: 'pair-name', text: pair.runner_name }),
        h('div', { class: 'app-meta' }, badges)
      ),
      h('dl', { class: 'facts' },
        fact('Runner container', runnerText),
        fact('Dind', dindText),
        fact('GitHub', githubText),
        fact('Local lifecycle', lifecycleText),
        renderResources('Runner resources', pair.resources ? pair.resources.runner : null),
        renderResources('Dind resources', pair.resources ? pair.resources.dind : null)
      ),
      jobNodes,
      recovery.reset || recovery.logs
        ? h('div', { class: 'recovery' },
            h('span', { text: 'Recovery:' }),
            recovery.reset ? h('code', { text: recovery.reset }) : null,
            recovery.logs ? h('code', { text: recovery.logs }) : null
          )
        : null,
      details
    );
  }

  function renderJobList(title, jobs) {
    if (!jobs || jobs.length === 0) return null;
    return h('div', null,
      h('h3', { text: title + ' (' + jobs.length + ')' }),
      h('ul', { class: 'jobs-list' }, jobs.map(function (job) {
        return h('li', null,
          h('span', { class: 'job-name', text: job.name }),
          job.workflow ? h('span', { text: job.workflow }) : null,
          job.head_branch ? h('span', { class: 'job-meta', text: job.head_branch }) : null,
          job.run_number ? h('span', { class: 'job-meta', text: 'run #' + job.run_number }) : null,
          job.labels && job.labels.length ? h('span', { class: 'job-meta', text: '[' + job.labels.join(', ') + ']' }) : null,
          job.html_url ? safeGithubLink(job.html_url, 'view run') : null
        );
      }))
    );
  }

  function renderApp(app) {
    const classes = ['app-card', 'app-card-' + (app.health || 'ok')];
    if (!app.configured) classes.push('app-card-muted');
    const repoUrl = 'https://github.com/' + app.repo;
    const badges = [
      healthBadge(app.health),
      h('span', { class: 'badge badge-info', text: app.stack || 'stack?' }),
      h('span', { class: 'badge badge-muted', text: app.configured ? 'configured' : 'not configured' })
    ];
    const pairs = app.pairs || [];
    const pairSection = pairs.length
      ? h('div', { class: 'pair-list' }, pairs.map(renderPair))
      : h('p', { class: 'empty-note', text: 'No runner pairs running.' });

    const githubErrors = app.github_errors || {};
    const errorNotes = [];
    if (githubErrors.runners) errorNotes.push(h('p', { class: 'empty-note', text: 'GitHub runners error: ' + githubErrors.runners }));
    if (githubErrors.runs) errorNotes.push(h('p', { class: 'empty-note', text: 'GitHub runs error: ' + githubErrors.runs }));

    const latest = app.latest_run;
    const latestNode = latest
      ? h('div', { class: 'job-line' },
          h('span', { class: 'job-meta', text: 'Latest run:' }),
          h('span', { class: 'job-name', text: latest.name + ' #' + latest.run_number }),
          h('span', { class: 'job-meta', text: (latest.conclusion || latest.status) + (latest.head_branch ? ' · ' + latest.head_branch : '') + ' · ' + relativeTime(latest.updated_at) }),
          latest.html_url ? safeGithubLink(latest.html_url, 'view run') : null
        )
      : null;

    return h('article', { class: classes.join(' ') },
      h('div', { class: 'app-head' },
        h('div', { class: 'app-title' },
          h('h2', { text: app.app }),
          h('a', { class: 'app-repo', href: repoUrl, target: '_blank', rel: 'noopener noreferrer', text: app.repo })
        ),
        h('div', { class: 'app-meta' }, badges)
      ),
      app.labels && app.labels.length
        ? h('div', { class: 'app-labels' }, 'Labels: ' + app.labels.join(', '))
        : null,
      !app.configured
        ? h('p', { class: 'empty-note', text: 'No secret configured — GitHub checks skipped (stub or not onboarded).' })
        : null,
      pairSection,
      renderJobList('Active jobs', app.active_jobs),
      renderJobList('Queued jobs', app.queued_jobs),
      latestNode,
      errorNotes
    );
  }

  function renderErrors(data) {
    const errors = data.errors || [];
    if (errors.length === 0) return [];
    return [
      h('h2', { text: 'Data source errors (' + errors.length + ')' }),
      h('ul', { class: 'errors-list' }, errors.map(function (err) {
        return h('li', null, h('code', { text: err.source }), ' — ', err.message);
      }))
    ];
  }

  function renderFooter(data) {
    return [
      h('span', null, 'Snapshot: ', h('code', { text: data.generated_at ? formatTimestamp(data.generated_at) : '—' }), ' (', relativeTime(data.generated_at), ')'),
      h('span', null, 'UI refresh: every ' + (REFRESH_MS / 1000) + 's'),
      h('span', null, 'Raw JSON: ', h('a', { href: '/api/status', text: '/api/status' }))
    ];
  }

  function render(data) {
    state.data = data;
    const staleBanner = document.getElementById('stale-banner');
    if (staleBanner) {
      if (data.stale || data.last_error) {
        staleBanner.hidden = false;
        staleBanner.textContent = 'Collection problem — showing last snapshot' +
          (data.generated_at ? ' from ' + relativeTime(data.generated_at) : '') +
          (data.last_error ? ': ' + data.last_error : '');
      } else {
        staleBanner.hidden = true;
        staleBanner.textContent = '';
      }
    }
    replace('summary', renderSummary(data));
    replace('alerts', renderAlerts(data));
    replace('apps', (data.apps || []).map(renderApp));
    replace('errors', renderErrors(data));
    replace('footer', renderFooter(data));
  }

  function setRefreshStatus(text, tone) {
    const el = document.getElementById('refresh-status');
    if (!el) return;
    el.textContent = text;
    el.className = 'pill' + (tone ? ' pill-' + tone : '');
  }

  function updateFreshness() {
    if (state.fetchError) {
      setRefreshStatus('Connection error: ' + state.fetchError, 'critical');
      return;
    }
    if (state.paused) {
      setRefreshStatus('Paused' + (state.data && state.data.generated_at ? ' · snapshot ' + relativeTime(state.data.generated_at) : ''), '');
      return;
    }
    if (state.data && state.data.generated_at) {
      const stale = state.data.stale || state.data.last_error;
      setRefreshStatus((stale ? 'Stale · ' : 'Updated ') + relativeTime(state.data.generated_at), stale ? 'critical' : 'ok');
    }
  }

  async function load() {
    if (state.loading) return;
    state.loading = true;
    setRefreshStatus('Refreshing…', '');
    try {
      const response = await fetch('/api/status', { cache: 'no-store' });
      if (!response.ok) throw new Error('HTTP ' + response.status);
      const data = await response.json();
      state.fetchError = null;
      render(data);
    } catch (err) {
      state.fetchError = err && err.message ? err.message : String(err);
    } finally {
      state.loading = false;
      updateFreshness();
    }
  }

  function schedule() {
    if (state.timer) clearTimeout(state.timer);
    state.timer = null;
    if (!state.paused) {
      state.timer = setTimeout(async function () {
        await load();
        schedule();
      }, REFRESH_MS);
    }
  }

  function init() {
    const refreshBtn = document.getElementById('refresh-btn');
    const pauseBtn = document.getElementById('pause-btn');
    if (refreshBtn) {
      refreshBtn.addEventListener('click', function () { load(); });
    }
    if (pauseBtn) {
      pauseBtn.addEventListener('click', function () {
        state.paused = !state.paused;
        pauseBtn.setAttribute('aria-pressed', state.paused ? 'true' : 'false');
        pauseBtn.textContent = state.paused ? 'Resume auto-refresh' : 'Pause auto-refresh';
        updateFreshness();
        schedule();
      });
    }
    render({ summary: {}, alerts: [], apps: [], errors: [], generated_at: null });
    load().then(schedule);
    setInterval(updateFreshness, 1000);
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init);
  } else {
    init();
  }
})();
