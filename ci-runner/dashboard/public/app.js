(function () {
  'use strict';

  const REFRESH_MS = 5000;
  const LOG_REFRESH_MS = 2000;
  const state = {
    paused: false,
    timer: null,
    data: null,
    fetchError: null,
    loading: false,
    activeTab: { type: 'overview' },
    logViewer: null,
    archive: {
      loaded: false,
      loading: false,
      actionsEnabled: true,
      running: false,
      currentRunId: null,
      runs: [],
      displayedRun: null,
      pollTimer: null,
      lastPreview: null,
      confirmOpen: false
    }
  };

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

  function appRoute(name) {
    return '#/app/' + encodeURIComponent(name);
  }

  function hashForTab(tab) {
    if (!tab) return '#/overview';
    if (tab.type === 'app') return appRoute(tab.app);
    if (tab.type === 'archive') return '#/archive';
    return '#/overview';
  }

  function readTabFromHash() {
    const hash = window.location.hash || '';
    if (hash === '#/archive') return { type: 'archive' };
    const match = hash.match(/^#\/app\/(.+)$/);
    if (match) {
      let name = match[1];
      try {
        name = decodeURIComponent(name);
      } catch (err) {
        // Keep the raw hash segment if it is not valid percent-encoding.
      }
      if (name) return { type: 'app', app: name };
    }
    return { type: 'overview' };
  }

  function selectTab(tab) {
    state.activeTab = tab;
    const next = hashForTab(tab);
    if (window.location.hash !== next) {
      if (window.history && window.history.pushState) {
        window.history.pushState(null, '', next);
      } else {
        window.location.hash = next;
      }
    }
    renderDashboard(state.data);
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

  function renderAlertsList(alerts, title) {
    const heading = h('h2', { text: (title || 'Alerts') + ' (' + alerts.length + ')' });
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

  function renderAlertsSection(alerts, title) {
    return h('section', { class: 'alerts', 'aria-label': title || 'Alerts' },
      renderAlertsList(alerts, title));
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

  function renderPair(pair, appName) {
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
          job.html_url ? safeGithubLink(job.html_url, 'GitHub') : null,
          job.id && appName ? logButton(appName, job) : null,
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

  function renderJobList(title, jobs, appName, allowLogs) {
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
          job.html_url ? safeGithubLink(job.html_url, 'GitHub') : null,
          allowLogs && job.id && appName ? logButton(appName, job) : null
        );
      }))
    );
  }

  function renderLatestRun(app, latest) {
    const header = h('div', { class: 'job-line' },
      h('span', { class: 'job-meta', text: 'Latest run:' }),
      h('span', { class: 'job-name', text: latest.name + ' #' + latest.run_number }),
      h('span', {
        class: 'job-meta',
        text: (latest.conclusion || latest.status) +
          (latest.head_branch ? ' · ' + latest.head_branch : '') +
          ' · ' + relativeTime(latest.updated_at)
      }),
      latest.html_url ? safeGithubLink(latest.html_url, 'GitHub run') : null
    );
    const jobs = latest.jobs || [];
    if (jobs.length === 0) {
      return h('div', { class: 'latest-run' }, header);
    }
    const items = jobs.map(function (job) {
      return h('li', null,
        h('span', { class: 'job-name', text: job.name }),
        h('span', { class: 'job-meta', text: job.conclusion || job.status || 'unknown' }),
        job.runner_name ? h('span', { class: 'job-meta', text: job.runner_name }) : null,
        job.id ? logButton(app.app, job) : null,
        job.html_url ? safeGithubLink(job.html_url, 'GitHub') : null
      );
    });
    return h('div', { class: 'latest-run' },
      header,
      h('details', { class: 'run-jobs', open: '' },
        h('summary', { text: 'Jobs in latest run (' + jobs.length + ') — view logs locally' }),
        h('ul', { class: 'jobs-list' }, items)
      )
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
      ? h('div', { class: 'pair-list' }, pairs.map(function (pair) { return renderPair(pair, app.app); }))
      : h('p', { class: 'empty-note', text: 'No runner pairs running.' });

    const githubErrors = app.github_errors || {};
    const errorNotes = [];
    if (githubErrors.runners) errorNotes.push(h('p', { class: 'empty-note', text: 'GitHub runners error: ' + githubErrors.runners }));
    if (githubErrors.runs) errorNotes.push(h('p', { class: 'empty-note', text: 'GitHub runs error: ' + githubErrors.runs }));

    const latest = app.latest_run;
    const latestNode = latest ? renderLatestRun(app, latest) : null;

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
      renderJobList('Active jobs', app.active_jobs, app.app, true),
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

  function renderAppTile(app) {
    const pairs = app.pairs || [];
    const online = pairs.filter(function (pair) {
      return pair.github && pair.github.registered && pair.github.status === 'online';
    }).length;
    const busy = pairs.filter(function (pair) {
      return (pair.github && pair.github.busy) || (pair.lifecycle && pair.lifecycle.state === 'busy');
    }).length;
    const activeJobs = (app.active_jobs || []).length;
    const queuedJobs = (app.queued_jobs || []).length;
    const stats = pairs.length + ' pair' + (pairs.length === 1 ? '' : 's') + ' · ' + online + ' online · ' + busy + ' busy';
    const jobStats = (activeJobs || queuedJobs) ? ' · ' + activeJobs + ' active / ' + queuedJobs + ' queued' : '';
    return h('a', {
      class: 'app-tile app-tile-' + (app.health || 'ok'),
      href: appRoute(app.app),
      'aria-label': 'Open ' + app.app + ' dashboard'
    },
      h('div', { class: 'app-tile-head' },
        h('span', { class: 'app-tile-name', text: app.app }),
        healthBadge(app.health)
      ),
      h('div', { class: 'app-tile-meta' },
        h('code', { text: app.repo }),
        app.stack ? h('span', { text: app.stack }) : null,
        !app.configured ? h('span', { text: 'not configured' }) : null
      ),
      h('div', { class: 'app-tile-stats', text: stats + jobStats })
    );
  }

  function renderOverviewTab(data, apps) {
    return [
      h('section', { class: 'summary-grid', 'aria-label': 'Summary' }, renderSummary(data)),
      renderAlertsSection(data.alerts || [], 'Alerts'),
      h('section', { class: 'overview-apps', 'aria-label': 'Apps' },
        h('h2', { text: 'Apps (' + apps.length + ')' }),
        apps.length
          ? h('div', { class: 'app-tiles' }, apps.map(renderAppTile))
          : h('p', { class: 'empty-note', text: 'No apps configured.' })
      )
    ];
  }

  function renderAppTab(data, app) {
    const relevant = (data.alerts || []).filter(function (alert) {
      return !alert.app || alert.app === app.app;
    });
    return [
      renderAlertsSection(relevant, app.app + ' alerts'),
      h('section', { class: 'app-panel', 'aria-label': app.app }, renderApp(app))
    ];
  }

  function renderTabs(apps, activeTab) {
    const tabs = [{ type: 'overview', label: 'Overview' }]
      .concat(apps.map(function (app) {
        return { type: 'app', app: app.app, label: app.app, health: app.health };
      }))
      .concat([{ type: 'archive', label: 'Archive' }]);
    const buttons = tabs.map(function (tab) {
      const selected = tab.type === activeTab.type &&
        (tab.type !== 'app' || tab.app === activeTab.app);
      const idSuffix = tab.type === 'app' ? 'app-' + tab.app : tab.type;
      const id = 'tab-' + idSuffix.replace(/[^A-Za-z0-9_-]/g, '-');
      const children = [];
      if (tab.type === 'app') {
        children.push(h('span', {
          class: 'tab-dot tab-dot-' + (tab.health || 'ok'),
          'aria-hidden': 'true'
        }));
      }
      children.push(h('span', { text: tab.label }));
      const button = h('button', {
        type: 'button',
        class: 'tab' + (selected ? ' tab-active' : ''),
        role: 'tab',
        id: id,
        'aria-selected': selected ? 'true' : 'false',
        'aria-controls': tab.type === 'archive' ? 'archive-panel' : 'tab-panel',
        tabindex: selected ? '0' : '-1'
      }, children);
      button.addEventListener('click', function () {
        selectTab(tab.type === 'app' ? { type: 'app', app: tab.app } : { type: tab.type });
      });
      return button;
    });
    buttons.forEach(function (button, index) {
      button.addEventListener('keydown', function (event) {
        let nextIndex = null;
        if (event.key === 'ArrowRight') nextIndex = (index + 1) % buttons.length;
        else if (event.key === 'ArrowLeft') nextIndex = (index - 1 + buttons.length) % buttons.length;
        else if (event.key === 'Home') nextIndex = 0;
        else if (event.key === 'End') nextIndex = buttons.length - 1;
        if (nextIndex !== null) {
          event.preventDefault();
          buttons[nextIndex].focus();
          buttons[nextIndex].click();
        }
      });
    });
    const nav = document.getElementById('tabs');
    if (nav) {
      nav.replaceChildren();
      append(nav, buttons);
    }
    const panel = document.getElementById('tab-panel');
    if (panel) {
      const activeButton = buttons.find(function (button) {
        return button.getAttribute('aria-selected') === 'true';
      });
      if (activeButton) panel.setAttribute('aria-labelledby', activeButton.id);
    }
  }

  function renderDashboard(data) {
    const safeData = data || {
      summary: {}, alerts: [], apps: [], errors: [], generated_at: null
    };
    const apps = safeData.apps || [];
    let active = state.activeTab || { type: 'overview' };
    let app = null;
    if (active.type === 'app') {
      app = apps.find(function (item) { return item.app === active.app; }) || null;
      // Keep the requested deep-link tab while the first snapshot is still loading
      // (no generated_at yet); only fall back to Overview once data proves the app is gone.
      if (!app && safeData.generated_at) {
        active = { type: 'overview' };
        state.activeTab = active;
      }
    }
    const staleBanner = document.getElementById('stale-banner');
    if (state.logViewer && (active.type !== 'app' || active.app !== state.logViewer.app)) {
      closeJobLog();
    }
    if (staleBanner) {
      if (safeData.stale || safeData.last_error) {
        staleBanner.hidden = false;
        staleBanner.textContent = 'Collection problem — showing last snapshot' +
          (safeData.generated_at ? ' from ' + relativeTime(safeData.generated_at) : '') +
          (safeData.last_error ? ': ' + safeData.last_error : '');
      } else {
        staleBanner.hidden = true;
        staleBanner.textContent = '';
      }
    }
    renderTabs(apps, active);
    const tabPanel = document.getElementById('tab-panel');
    const archivePanel = document.getElementById('archive-panel');
    if (active.type === 'archive') {
      if (tabPanel) tabPanel.hidden = true;
      if (archivePanel) archivePanel.hidden = false;
      ensureArchiveLoaded();
    } else {
      if (archivePanel) archivePanel.hidden = true;
      if (tabPanel) tabPanel.hidden = false;
      if (active.type === 'app' && app) {
        replace('tab-panel', renderAppTab(safeData, app));
      } else if (active.type === 'app') {
        replace('tab-panel', [h('p', { class: 'empty-note', text: 'Loading ' + active.app + '…' })]);
      } else {
        replace('tab-panel', renderOverviewTab(safeData, apps));
      }
    }
    replace('errors', renderErrors(safeData));
    replace('footer', renderFooter(safeData));
  }

  function render(data) {
    state.data = data;
    renderDashboard(data);
  }

  function logEl(id) {
    return document.getElementById(id);
  }

  function logButton(appName, job) {
    const button = h('button', { type: 'button', class: 'small-btn' }, 'View logs');
    button.addEventListener('click', function (event) {
      event.preventDefault();
      event.stopPropagation();
      openJobLog(appName, job, button);
    });
    return button;
  }

  function setLogStatus(text, tone) {
    const el = logEl('log-status');
    if (!el) return;
    el.textContent = text;
    el.className = 'pill' + (tone ? ' pill-' + tone : '');
  }

  function clearLogTimer(viewer) {
    if (viewer && viewer.timer) {
      clearTimeout(viewer.timer);
      viewer.timer = null;
    }
  }

  function trapLogModalFocus(event) {
    const section = logEl('log-viewer');
    if (!section) return;
    const focusables = Array.prototype.slice.call(
      section.querySelectorAll('button, [href], input, select, textarea, [tabindex]:not([tabindex="-1"])')
    ).filter(function (el) {
      return !el.disabled && !el.hidden && !el.closest('[hidden]');
    });
    if (focusables.length === 0) {
      event.preventDefault();
      section.focus();
      return;
    }
    const first = focusables[0];
    const last = focusables[focusables.length - 1];
    if (!section.contains(document.activeElement)) {
      event.preventDefault();
      (event.shiftKey ? last : first).focus();
      return;
    }
    if (event.shiftKey && document.activeElement === first) {
      event.preventDefault();
      last.focus();
    } else if (!event.shiftKey && document.activeElement === last) {
      event.preventDefault();
      first.focus();
    }
  }

  function closeJobLog() {
    const viewer = state.logViewer;
    if (viewer) clearLogTimer(viewer);
    state.logViewer = null;
    const section = logEl('log-viewer');
    if (section) section.hidden = true;
    const backdrop = logEl('log-backdrop');
    if (backdrop) backdrop.hidden = true;
    document.body.classList.remove('modal-open');
    const output = logEl('log-output');
    if (output) output.textContent = '';
    const errorBox = logEl('log-error');
    if (errorBox) {
      errorBox.hidden = true;
      errorBox.textContent = '';
    }
    const footer = logEl('log-footer');
    if (footer) footer.replaceChildren();
    setLogStatus('Idle', '');
    if (viewer && viewer.returnFocus && typeof viewer.returnFocus.focus === 'function') {
      try {
        viewer.returnFocus.focus({ preventScroll: true });
      } catch (err) {
        viewer.returnFocus.focus();
      }
    }
  }

  function openJobLog(appName, job, trigger) {
    closeJobLog();
    const viewer = {
      app: appName,
      job: job,
      data: null,
      timer: null,
      seq: 0,
      loading: false,
      returnFocus: trigger || document.activeElement
    };
    state.logViewer = viewer;
    const section = logEl('log-viewer');
    if (!section) return;
    const backdrop = logEl('log-backdrop');
    if (backdrop) backdrop.hidden = false;
    section.hidden = false;
    document.body.classList.add('modal-open');
    const title = logEl('log-title');
    if (title) title.textContent = 'Logs: ' + job.name;
    const meta = logEl('log-meta');
    if (meta) {
      meta.replaceChildren();
      const parts = [appName];
      if (job.workflow) parts.push(job.workflow);
      if (job.head_branch) parts.push(job.head_branch);
      if (job.run_number) parts.push('run #' + job.run_number);
      if (job.runner_name) parts.push(job.runner_name);
      meta.appendChild(h('span', { text: parts.join(' · ') }));
    }
    const githubLink = logEl('log-github');
    if (githubLink) {
      if (typeof job.html_url === 'string' && /^https:\/\/github\.com\//.test(job.html_url)) {
        githubLink.href = job.html_url;
        githubLink.hidden = false;
      } else {
        githubLink.hidden = true;
        githubLink.removeAttribute('href');
      }
    }
    const output = logEl('log-output');
    if (output) output.textContent = '';
    const errorBox = logEl('log-error');
    if (errorBox) {
      errorBox.hidden = true;
      errorBox.textContent = '';
    }
    const footer = logEl('log-footer');
    if (footer) footer.replaceChildren();
    setLogStatus('Loading…', '');
    if (section.focus) {
      try {
        section.focus({ preventScroll: true });
      } catch (err) {
        section.focus();
      }
    }
    fetchJobLog(viewer);
  }

  function scheduleLogFetch(viewer, delay) {
    clearLogTimer(viewer);
    if (!viewer || state.logViewer !== viewer) return;
    viewer.timer = setTimeout(function () {
      viewer.timer = null;
      fetchJobLog(viewer);
    }, delay);
  }

  function fetchJobLog(viewer) {
    if (!viewer || state.logViewer !== viewer) return;
    if (viewer.loading) {
      scheduleLogFetch(viewer, LOG_REFRESH_MS);
      return;
    }
    viewer.loading = true;
    const seq = ++viewer.seq;
    const url = '/api/jobs/' + encodeURIComponent(viewer.app) + '/' + encodeURIComponent(viewer.job.id) + '/log';
    fetch(url, { cache: 'no-store' })
      .then(function (response) {
        if (!response.ok) throw new Error('HTTP ' + response.status);
        return response.json();
      })
      .then(function (data) {
        viewer.loading = false;
        if (state.logViewer !== viewer || seq !== viewer.seq) return;
        viewer.data = data;
        renderLogData(viewer, data);
        if (data.state === 'completed' && data.available) {
          setLogStatus('Completed', 'ok');
          clearLogTimer(viewer);
        } else {
          setLogStatus(data.available ? 'Live' : (data.state === 'running' ? 'Waiting…' : 'Unavailable'),
            data.available ? 'ok' : 'warning');
          scheduleLogFetch(viewer, LOG_REFRESH_MS);
        }
      })
      .catch(function (err) {
        viewer.loading = false;
        if (state.logViewer !== viewer || seq !== viewer.seq) return;
        setLogStatus('Error', 'critical');
        const errorBox = logEl('log-error');
        if (errorBox) {
          errorBox.hidden = false;
          errorBox.textContent = 'Could not load job logs: ' + (err && err.message ? err.message : String(err));
        }
        scheduleLogFetch(viewer, LOG_REFRESH_MS);
      });
  }

  function renderLogData(viewer, data) {
    const output = logEl('log-output');
    const follow = logEl('log-follow');
    if (output) {
      const previousScroll = output.scrollTop;
      const following = follow ? follow.checked : true;
      output.textContent = data.content || '';
      if (following) {
        output.scrollTop = output.scrollHeight;
      } else {
        output.scrollTop = previousScroll;
      }
    }
    const errorBox = logEl('log-error');
    if (errorBox) {
      if (!data.available && data.error) {
        errorBox.hidden = false;
        errorBox.textContent = data.error;
      } else {
        errorBox.hidden = true;
        errorBox.textContent = '';
      }
    }
    const footer = logEl('log-footer');
    if (footer) {
      footer.replaceChildren();
      const bits = [];
      if (data.source) bits.push('Source: ' + (data.source === 'runner-log' ? 'runner live log' : 'GitHub job logs'));
      bits.push('Lines: ' + (data.content ? data.content.split('\n').length : 0));
      bits.push('Size: ' + formatBytes(data.bytes || 0) +
        (data.total_bytes && data.total_bytes > (data.bytes || 0) ? ' of ' + formatBytes(data.total_bytes) : ''));
      if (data.truncated) bits.push('Showing last ' + formatBytes(256 * 1024) + ' only');
      if (data.fetched_at) bits.push('Fetched ' + relativeTime(data.fetched_at));
      bits.forEach(function (text) { footer.appendChild(h('span', { text: text })); });
    }
  }

  function archiveEl(id) {
    return document.getElementById(id);
  }

  function canonicalArchiveOptions(options) {
    const teams = (options.teams || []).map(function (t) { return String(t).trim().toUpperCase(); }).filter(Boolean).sort();
    const projects = (options.projects || []).map(function (p) { return String(p).trim(); }).filter(Boolean).sort();
    const states = (options.states || []).slice().sort();
    return JSON.stringify({
      teams: teams,
      projects: projects,
      states: states,
      threshold: options.all ? null : options.threshold,
      keep: options.all ? null : options.keep,
      all: !!options.all
    });
  }

  function readArchiveForm() {
    const teamsRaw = archiveEl('archive-teams') ? archiveEl('archive-teams').value : '';
    const projectsRaw = archiveEl('archive-projects') ? archiveEl('archive-projects').value : '';
    const teams = teamsRaw.split(',').map(function (s) { return s.trim(); }).filter(Boolean);
    const projects = projectsRaw.split(',').map(function (s) { return s.trim(); }).filter(Boolean);
    const states = [];
    if (archiveEl('archive-state-completed') && archiveEl('archive-state-completed').checked) states.push('completed');
    if (archiveEl('archive-state-canceled') && archiveEl('archive-state-canceled').checked) states.push('canceled');
    if (archiveEl('archive-state-duplicate') && archiveEl('archive-state-duplicate').checked) states.push('duplicate');
    const thresholdRaw = archiveEl('archive-threshold') ? archiveEl('archive-threshold').value.trim() : '';
    const keepRaw = archiveEl('archive-keep') ? archiveEl('archive-keep').value.trim() : '';
    const threshold = thresholdRaw === '' ? 50 : Number(thresholdRaw);
    const keep = keepRaw === '' ? 5 : Number(keepRaw);
    const all = !!(archiveEl('archive-all') && archiveEl('archive-all').checked);
    if (states.length === 0) return { error: 'Select at least one closed state (Done, Canceled, or Duplicate).' };
    if (!Number.isInteger(threshold) || threshold < 0) {
      return { error: 'Crowded-board threshold must be a non-negative integer.' };
    }
    if (!Number.isInteger(keep) || keep < 0) {
      return { error: 'Keep most recent must be a non-negative integer.' };
    }
    return { options: { teams: teams, projects: projects, states: states, threshold: threshold, keep: keep, all: all } };
  }

  function archiveOptionsSummary(options) {
    const parts = [];
    parts.push(options.teams && options.teams.length
      ? 'teams ' + options.teams.join(', ').toUpperCase()
      : 'all teams');
    if (options.projects && options.projects.length) parts.push('projects ' + options.projects.join(', '));
    parts.push('states ' + (options.states || []).join(', '));
    parts.push(options.all
      ? 'archive all in scope'
      : 'threshold ' + options.threshold + ', keep ' + options.keep);
    return parts.join(' · ');
  }

  function showArchiveError(message) {
    const box = archiveEl('archive-form-error');
    if (!box) return;
    if (!message) {
      box.hidden = true;
      box.textContent = '';
      return;
    }
    box.hidden = false;
    box.textContent = message;
  }

  function setArchiveStatus(text, tone) {
    const el = archiveEl('archive-api-status');
    if (!el) return;
    el.textContent = text;
    el.className = 'pill' + (tone ? ' pill-' + tone : '');
  }

  function clearArchivePoll() {
    if (state.archive.pollTimer) {
      clearTimeout(state.archive.pollTimer);
      state.archive.pollTimer = null;
    }
  }

  function updateArchiveFormState() {
    const form = readArchiveForm();
    const dryBtn = archiveEl('archive-dry-run');
    const runBtn = archiveEl('archive-run');
    const cancelBtn = archiveEl('archive-cancel');
    const hint = archiveEl('archive-hint');
    const archive = state.archive;
    const valid = !form.error;
    const optionsKey = valid ? canonicalArchiveOptions(form.options) : null;
    const preview = archive.lastPreview;
    const previewMatches = !!(valid && preview && preview.optionsKey === optionsKey);
    const previewCount = previewMatches ? preview.count : null;
    const canRun = archive.actionsEnabled && !archive.running && valid && previewMatches && previewCount > 0;
    if (dryBtn) dryBtn.disabled = !archive.actionsEnabled || archive.running || !valid;
    if (runBtn) {
      runBtn.disabled = !canRun;
      if (!archive.actionsEnabled) runBtn.title = 'Actions are disabled unless the dashboard binds to localhost';
      else if (archive.running) runBtn.title = 'A run is already in progress';
      else if (!valid) runBtn.title = form.error || 'Fix the form options first';
      else if (!previewMatches) runBtn.title = 'Run a dry run preview for the current options first';
      else if (previewCount === 0) runBtn.title = 'Dry run found nothing to archive';
      else runBtn.title = '';
    }
    if (cancelBtn) cancelBtn.hidden = !archive.running;
    if (hint) {
      let text = '';
      if (!archive.actionsEnabled) text = 'Actions are disabled because the dashboard is not bound to localhost.';
      else if (archive.running) text = 'A run is in progress — output updates below.';
      else if (!valid) text = form.error;
      else if (previewMatches && previewCount === 0) text = 'Dry run found nothing to archive for these options.';
      else if (!previewMatches) text = 'Run a Dry run preview for these options to enable Archive.';
      else text = 'Preview selected ' + previewCount + ' ticket(s). Click Archive… and confirm to proceed.';
      hint.textContent = text;
    }
    if (!previewMatches && archive.confirmOpen) {
      archive.confirmOpen = false;
    }
    if (!archive.confirmOpen) {
      const confirmBox = archiveEl('archive-confirm');
      if (confirmBox) confirmBox.hidden = true;
    }
    return {
      valid: valid,
      options: form.options,
      optionsKey: optionsKey,
      previewMatches: previewMatches,
      previewCount: previewCount
    };
  }

  function openArchiveConfirm() {
    const form = readArchiveForm();
    if (form.error) {
      showArchiveError(form.error);
      return;
    }
    const info = updateArchiveFormState();
    if (!info.previewMatches || !info.previewCount) return;
    const archive = state.archive;
    archive.confirmOpen = true;
    const box = archiveEl('archive-confirm');
    const text = archiveEl('archive-confirm-text');
    if (text) {
      const options = form.options;
      const wholeWorkspace = options.all && !options.teams.length && !options.projects.length;
      text.textContent = 'Dry run preview selected ' + info.previewCount + ' closed ticket(s). ' +
        'This will archive them (' + archiveOptionsSummary(options) + ').' +
        (wholeWorkspace ? ' WARNING: archive all in scope is enabled for the whole workspace.' : '');
    }
    if (box) box.hidden = false;
    const yes = archiveEl('archive-confirm-yes');
    if (yes) yes.focus();
  }

  function postArchiveAction(path, payload) {
    return fetch(path, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'X-Runner-Dashboard-Action': '1'
      },
      body: JSON.stringify(payload || {})
    }).then(function (response) {
      return response.json().catch(function () { return {}; }).then(function (data) {
        if (!response.ok) throw new Error(data.error || ('HTTP ' + response.status));
        return data;
      });
    });
  }

  function submitArchiveRun(dryRun, confirm) {
    const form = readArchiveForm();
    if (form.error) {
      showArchiveError(form.error);
      return;
    }
    const options = form.options;
    const payload = {
      teams: options.teams,
      projects: options.projects,
      states: options.states,
      threshold: options.threshold,
      keep: options.keep,
      all: options.all,
      dry_run: dryRun === true,
      confirm: confirm === true
    };
    showArchiveError('');
    state.archive.confirmOpen = false;
    const confirmBox = archiveEl('archive-confirm');
    if (confirmBox) confirmBox.hidden = true;
    setArchiveStatus('Starting…', 'busy');
    postArchiveAction('/api/actions/archive/runs', payload)
      .then(function (run) {
        state.archive.running = true;
        state.archive.currentRunId = run.id;
        state.archive.displayedRun = run;
        displayArchiveRun(run);
        renderArchiveHistory();
        updateArchiveFormState();
        pollActiveArchiveRun(run.id);
        fetchArchiveSummary(false);
      })
      .catch(function (err) {
        state.archive.running = false;
        setArchiveStatus('Error', 'critical');
        showArchiveError('Could not start run: ' + (err && err.message ? err.message : String(err)));
        updateArchiveFormState();
      });
  }

  function onArchiveRunFinished(run) {
    if (run.mode === 'dry-run' && run.status === 'succeeded') {
      const match = (run.output || '').match(/Done\. Archived:\s*(\d+)/);
      let count = match ? Number(match[1]) : 0;
      if (/Nothing to archive\./.test(run.output || '')) count = 0;
      state.archive.lastPreview = {
        optionsKey: canonicalArchiveOptions(run.options || {}),
        count: count,
        runId: run.id
      };
      showArchiveError('');
    } else {
      state.archive.lastPreview = null;
    }
    updateArchiveFormState();
  }

  function displayArchiveRun(run) {
    const section = archiveEl('archive-run-state');
    if (!section) return;
    section.hidden = false;
    const title = archiveEl('archive-run-title');
    if (title) {
      title.textContent = 'Run #' + run.id + ' · ' +
        (run.mode === 'dry-run' ? 'Dry run preview' : 'Archive');
    }
    const meta = archiveEl('archive-run-meta');
    if (meta) {
      meta.replaceChildren();
      const parts = [];
      if (run.started_at) parts.push('started ' + relativeTime(run.started_at));
      if (run.options) parts.push(archiveOptionsSummary(run.options));
      meta.appendChild(h('span', { text: parts.join(' · ') }));
      if (run.command) meta.appendChild(h('div', { class: 'log-event', text: run.command }));
    }
    const statusEl = archiveEl('archive-run-status');
    if (statusEl) {
      const labels = { running: 'Running…', succeeded: 'Succeeded', failed: 'Failed', canceled: 'Canceled' };
      const tones = { running: 'busy', succeeded: 'ok', failed: 'critical', canceled: 'warning' };
      statusEl.textContent = labels[run.status] || run.status;
      statusEl.className = 'pill' + (tones[run.status] ? ' pill-' + tones[run.status] : '');
    }
    const output = archiveEl('archive-output');
    const follow = archiveEl('archive-follow');
    if (output) {
      const previousScroll = output.scrollTop;
      const following = follow ? follow.checked : true;
      output.textContent = run.output || '';
      if (following) output.scrollTop = output.scrollHeight;
      else output.scrollTop = previousScroll;
    }
    const footer = archiveEl('archive-run-footer');
    if (footer) {
      footer.replaceChildren();
      const bits = [];
      if (run.exit_code !== null && run.exit_code !== undefined) bits.push('Exit code: ' + run.exit_code);
      if (run.started_at && run.finished_at) {
        const seconds = Math.max(0, Math.round((new Date(run.finished_at) - new Date(run.started_at)) / 1000));
        bits.push('Duration: ' + formatDuration(seconds));
      }
      bits.push('Size: ' + formatBytes(run.bytes || 0));
      if (run.truncated) bits.push('Showing last ' + formatBytes(256 * 1024) + ' only');
      if (run.canceled) bits.push('Canceled');
      if (run.timed_out) bits.push('Timed out');
      if (run.finished_at) bits.push('Finished ' + relativeTime(run.finished_at));
      if (run.error) bits.push('Error: ' + run.error);
      bits.forEach(function (text) { footer.appendChild(h('span', { text: text })); });
    }
  }

  function renderArchiveHistory() {
    const section = archiveEl('archive-history-section');
    const list = archiveEl('archive-history');
    if (!list) return;
    list.replaceChildren();
    const runs = state.archive.runs || [];
    if (section) section.hidden = runs.length === 0;
    runs.forEach(function (run) {
      const button = h('button', { type: 'button', class: 'small-btn' }, 'View');
      button.addEventListener('click', function () { viewArchiveRun(run.id); });
      list.appendChild(h('li', null,
        h('span', { class: 'job-name', text: '#' + run.id + ' ' + (run.mode === 'dry-run' ? 'dry-run' : 'archive') }),
        h('span', { class: 'job-meta', text: run.status }),
        h('span', { class: 'job-meta', text: run.started_at ? relativeTime(run.started_at) : '' }),
        button
      ));
    });
  }

  function pollActiveArchiveRun(id) {
    clearArchivePoll();
    const tick = function () {
      state.archive.pollTimer = null;
      if (state.archive.currentRunId !== id) return;
      fetch('/api/actions/archive/runs/' + encodeURIComponent(id), { cache: 'no-store' })
        .then(function (response) {
          if (!response.ok) throw new Error('HTTP ' + response.status);
          return response.json();
        })
        .then(function (run) {
          if (run.status === 'running') {
            state.archive.running = true;
            state.archive.currentRunId = id;
            if (state.archive.displayedRun && state.archive.displayedRun.id === id) {
              state.archive.displayedRun = run;
              displayArchiveRun(run);
            }
            updateArchiveFormState();
            state.archive.pollTimer = setTimeout(tick, 1000);
          } else {
            state.archive.running = false;
            state.archive.currentRunId = null;
            if (state.archive.displayedRun && state.archive.displayedRun.id === id) {
              state.archive.displayedRun = run;
              displayArchiveRun(run);
              onArchiveRunFinished(run);
            } else {
              updateArchiveFormState();
            }
            fetchArchiveSummary(false);
          }
        })
        .catch(function () {
          if (state.archive.currentRunId === id) {
            state.archive.pollTimer = setTimeout(tick, 2000);
          }
        });
    };
    tick();
  }

  function viewArchiveRun(id) {
    fetch('/api/actions/archive/runs/' + encodeURIComponent(id), { cache: 'no-store' })
      .then(function (response) {
        if (!response.ok) throw new Error('HTTP ' + response.status);
        return response.json();
      })
      .then(function (run) {
        state.archive.displayedRun = run;
        displayArchiveRun(run);
        updateArchiveFormState();
        if (run.status === 'running') {
          state.archive.currentRunId = run.id;
          state.archive.running = true;
          pollActiveArchiveRun(run.id);
        }
      })
      .catch(function (err) {
        showArchiveError('Could not load run: ' + (err && err.message ? err.message : String(err)));
      });
  }

  function fetchArchiveSummary(autoView) {
    const archive = state.archive;
    if (archive.loading) return;
    archive.loading = true;
    fetch('/api/actions/archive', { cache: 'no-store' })
      .then(function (response) {
        if (!response.ok) throw new Error('HTTP ' + response.status);
        return response.json();
      })
      .then(function (data) {
        archive.loading = false;
        archive.actionsEnabled = data.actions_enabled !== false;
        archive.running = data.running === true;
        archive.currentRunId = data.current_run_id || null;
        archive.runs = data.runs || [];
        if (!archive.actionsEnabled) setArchiveStatus('Actions disabled', 'warning');
        else if (archive.running) setArchiveStatus('Running…', 'busy');
        else setArchiveStatus('Ready', 'ok');
        renderArchiveHistory();
        updateArchiveFormState();
        if (data.running && data.current_run_id) {
          if (autoView && (!archive.displayedRun || archive.displayedRun.id !== data.current_run_id)) {
            viewArchiveRun(data.current_run_id);
          } else if (!archive.pollTimer) {
            pollActiveArchiveRun(data.current_run_id);
          }
        } else if (autoView && archive.runs.length && !archive.displayedRun) {
          viewArchiveRun(archive.runs[0].id);
        }
      })
      .catch(function (err) {
        archive.loading = false;
        setArchiveStatus('Unavailable', 'critical');
        showArchiveError('Could not load archive status: ' + (err && err.message ? err.message : String(err)));
      });
  }

  function ensureArchiveLoaded() {
    if (!state.archive.loaded) {
      state.archive.loaded = true;
      fetchArchiveSummary(true);
    }
  }

  function initArchivePanel() {
    const form = archiveEl('archive-form');
    if (form) {
      form.addEventListener('submit', function (event) {
        event.preventDefault();
        submitArchiveRun(true, false);
      });
      form.addEventListener('input', function () { updateArchiveFormState(); });
      form.addEventListener('change', function () { updateArchiveFormState(); });
    }
    const runBtn = archiveEl('archive-run');
    if (runBtn) runBtn.addEventListener('click', function () { openArchiveConfirm(); });
    const cancelBtn = archiveEl('archive-cancel');
    if (cancelBtn) {
      cancelBtn.addEventListener('click', function () {
        const id = state.archive.currentRunId;
        if (!id) return;
        postArchiveAction('/api/actions/archive/runs/' + encodeURIComponent(id) + '/cancel', {})
          .catch(function (err) {
            showArchiveError('Could not cancel run: ' + (err && err.message ? err.message : String(err)));
          });
      });
    }
    const confirmYes = archiveEl('archive-confirm-yes');
    if (confirmYes) {
      confirmYes.addEventListener('click', function () {
        const box = archiveEl('archive-confirm');
        if (box) box.hidden = true;
        state.archive.confirmOpen = false;
        submitArchiveRun(false, true);
      });
    }
    const confirmNo = archiveEl('archive-confirm-no');
    if (confirmNo) {
      confirmNo.addEventListener('click', function () {
        const box = archiveEl('archive-confirm');
        if (box) box.hidden = true;
        state.archive.confirmOpen = false;
      });
    }
    const follow = archiveEl('archive-follow');
    if (follow) {
      follow.addEventListener('change', function () {
        if (follow.checked) {
          const output = archiveEl('archive-output');
          if (output) output.scrollTop = output.scrollHeight;
        }
      });
    }
    updateArchiveFormState();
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
    const logClose = document.getElementById('log-close');
    if (logClose) {
      logClose.addEventListener('click', function () { closeJobLog(); });
    }
    const logBackdrop = document.getElementById('log-backdrop');
    if (logBackdrop) {
      logBackdrop.addEventListener('click', function () { closeJobLog(); });
    }
    const logRefresh = document.getElementById('log-refresh');
    if (logRefresh) {
      logRefresh.addEventListener('click', function () {
        if (state.logViewer) fetchJobLog(state.logViewer);
      });
    }
    const logFollow = document.getElementById('log-follow');
    if (logFollow) {
      logFollow.addEventListener('change', function () {
        if (logFollow.checked) {
          const output = document.getElementById('log-output');
          if (output) output.scrollTop = output.scrollHeight;
        }
      });
    }
    document.addEventListener('keydown', function (event) {
      if (!state.logViewer) return;
      if (event.key === 'Escape') {
        event.preventDefault();
        closeJobLog();
      } else if (event.key === 'Tab') {
        trapLogModalFocus(event);
      }
    });
    initArchivePanel();
    const skipLink = document.querySelector('.skip-link');
    if (skipLink) {
      skipLink.addEventListener('click', function (event) {
        event.preventDefault();
        const content = document.getElementById('content');
        if (content) {
          content.setAttribute('tabindex', '-1');
          content.focus();
        }
      });
    }
    state.activeTab = readTabFromHash();
    window.addEventListener('hashchange', function () {
      state.activeTab = readTabFromHash();
      renderDashboard(state.data);
    });
    window.addEventListener('popstate', function () {
      state.activeTab = readTabFromHash();
      renderDashboard(state.data);
    });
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
