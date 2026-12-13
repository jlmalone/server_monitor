import { closeSync, constants, fstatSync, openSync, readSync } from 'node:fs';
import { homedir } from 'node:os';
import { isAbsolute, join } from 'node:path';

const maximumBytes = 256 * 1024;
const timestamp = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/;
const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const integer = value => Number.isSafeInteger(value) && value >= 0;

function readObservation(path) {
  let fd;
  try {
    fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const stat = fstatSync(fd);
    if (!stat.isFile() || stat.size > maximumBytes) return { state: 'invalid-file' };
    const buffer = Buffer.alloc(maximumBytes + 1);
    let length = 0;
    while (length < buffer.length) {
      const bytes = readSync(fd, buffer, length, buffer.length - length, null);
      if (bytes === 0) break;
      length += bytes;
    }
    const final = fstatSync(fd);
    if (length > maximumBytes || length !== stat.size || final.ctimeMs !== stat.ctimeMs) {
      return { state: 'incomplete-read' };
    }
    const value = JSON.parse(buffer.toString('utf8', 0, length));
    if (!value || typeof value !== 'object' || Array.isArray(value)) return { state: 'invalid-report' };
    return { state: 'read', value, modifiedAt: stat.mtimeMs };
  } catch (error) {
    const state = error.code === 'ENOENT' ? 'missing' : 'unavailable';
    return { state };
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

function fresh(value, now, maximumSeconds) {
  if (typeof value !== 'string' || !timestamp.test(value)) return false;
  const age = now - Date.parse(value);
  return age >= 0 && age <= maximumSeconds * 1000;
}

function lastReport(path, now, dateField, maximumSeconds, validate) {
  const file = readObservation(path);
  if (file.state !== 'read') return { state: file.state };
  const { value, modifiedAt } = file;
  if (!validate(value)) return { state: 'invalid-report' };
  const age = now - modifiedAt;
  const maximum = typeof maximumSeconds === 'function' ? maximumSeconds(value) : maximumSeconds;
  if (age < 0 || age > maximum * 1000 || !fresh(value[dateField], now, maximum)) {
    return { state: 'unverified-freshness', observedAt: value[dateField] ?? null };
  }
  const validUntil = new Date(Math.min(Date.parse(value[dateField]), modifiedAt) + maximum * 1000).toISOString();
  return { state: 'current', observedAt: value[dateField], validUntil, value };
}

function network(now) {
  const { value, ...evidence } = lastReport('/tmp/darkmesh-status.json', now, 'timestamp', report =>
    integer(report.max_age_seconds) ? Math.max(10, Math.min(60, report.max_age_seconds)) : 60,
  report => [3, 4, 5].includes(report.schema) && typeof report.internet_ok === 'boolean' &&
    (report.schema !== 5 || (typeof report.machine_id === 'string' && uuid.test(report.machine_id))));
  if (!value) return evidence;
  const pf = value.pf;
  const confirmed = pf?.healthcheck_validated === true && pf.evidence_reason === 'confirmed' &&
    pf.operation_succeeded !== false && pf.pf_enabled === true && pf.pf_anchor === 'com.apple/vpn-guard' &&
    pf.pf_anchor_evaluated === true && typeof pf.pf_kill_active === 'boolean' &&
    pf.pf_kill_requested === pf.pf_kill_active && fresh(pf.checked_at, now, 120);
  return {
    ...evidence,
    machineId: value.schema === 5 ? value.machine_id.toLowerCase() : null,
    statusSchema: value.schema,
    internetAvailable: value.internet_ok,
    posture: value.posture_profile ?? null,
    supervisorHealthy: typeof value.services_ok === 'boolean' ? value.services_ok : null,
    containment: confirmed ? (pf.pf_kill_active ? 'confirmed-blocking' : 'confirmed-clear') : 'unverified',
    containmentObservedAt: confirmed ? pf.checked_at : null,
    containmentValidUntil: confirmed
      ? new Date(Math.min(Date.parse(evidence.validUntil), Date.parse(pf.checked_at) + 120_000)).toISOString() : null,
    containmentPolicyDigest: confirmed && typeof pf.policy_generation === 'string' && /^[0-9a-f]{64}$/.test(pf.policy_generation)
      ? pf.policy_generation : null,
  };
}

function supervisor(path, now) {
  const { value, ...evidence } = lastReport(path, now, 'timestamp', 90, report => {
    if (report.schema !== 2 || !Array.isArray(report.scheduledJobs) || report.scheduledJobs.length > 256) return false;
    const ids = report.scheduledJobs.map(job => job?.id);
    return ids.every(id => typeof id === 'string' && id.length > 0) && new Set(ids).size === ids.length;
  });
  if (!value) return evidence;
  return {
    ...evidence,
    configLoaded: value.configLoaded === true,
    scheduledSlotLimit: value.scheduledJobLimit ?? null,
    scheduledSlotsHeld: value.scheduledJobSlotsHeld ?? null,
    jobs: value.scheduledJobs.map(job => ({
      id: job.id,
      running: job.running === true,
      waitingForAdmission: job.waitingForAdmission === true,
      terminationUncertain: job.terminationUncertain === true,
      runID: job.runID ?? null,
      lastRunAt: job.lastRunAt ?? null,
      lastExitStatus: job.lastExitStatus ?? null,
      lastLaunchSkipped: typeof job.lastLaunchSkipped === 'boolean' ? job.lastLaunchSkipped : null,
      deferredAt: value.configLoaded === true && job.running === false &&
        (job.lastExitStatus === 75 || (job.lastLaunchSkipped === true && job.timedOut === true)) &&
        job.terminationUncertain === false && job.runID == null &&
        typeof job.lastRunAt === 'string' && Date.parse(job.lastRunAt) <= Date.parse(value.timestamp)
        ? job.lastRunAt : null,
      scheduledSlotCost: job.scheduledSlotCost ?? null,
      completionScope: job.completionScope ?? null,
      lastCompletionScope: job.lastCompletionScope ?? null,
    })),
    removedJobHolds: value.removedJobHolds ?? {},
  };
}

function queues(configPath, home, now) {
  const config = readObservation(configPath);
  if (config.state !== 'read') return { state: config.state };
  if (!Array.isArray(config.value.sources)) return { state: 'invalid-report' };
  const sources = config.value.sources.slice(0, 16).map(source => {
    const label = typeof source?.label === 'string' ? source.label : null;
    const configured = source?.statusFile;
    if (typeof configured !== 'string') return { label, state: 'no-local-snapshot' };
    const path = configured.startsWith('~/') ? join(home, configured.slice(2)) : configured;
    if (!isAbsolute(path)) return { label, state: 'invalid-path' };
    const maximumAge = Number.isFinite(source.maxActiveSnapshotAgeSeconds)
      ? Math.min(300, Math.max(10, source.maxActiveSnapshotAgeSeconds)) : 30;
    const { value, ...evidence } = lastReport(path, now, 'generatedAt', maximumAge, report =>
      ['running', 'pending', 'failed'].every(key => integer(report.summary?.[key])));
    const counts = value ? {
      running: value.summary.running, pending: value.summary.pending, failed: value.summary.failed,
    } : null;
    return { label, ...evidence, counts };
  });
  return { state: 'observations', sources, omittedSources: config.value.sources.length - sources.length };
}

function storage(path, now) {
  const cache = readObservation(path);
  if (cache.state !== 'read') return { state: cache.state };
  if (cache.value.schema !== 1 || !Array.isArray(cache.value.machines)) return { state: 'invalid-report' };
  const machines = cache.value.machines.flatMap(machine => {
    // Swift JSONEncoder Date values are seconds since 2001-01-01.
    const observed = (machine?.observed + 978307200) * 1000;
    if (typeof machine?.name !== 'string' || !Number.isFinite(machine.observed) ||
        observed > now || observed < 0 || !Array.isArray(machine.drives)) return [];
    const drives = machine.drives.filter(drive => typeof drive?.mount === 'string' &&
      integer(drive.total) && integer(drive.free) && drive.total > 0 && drive.free <= drive.total);
    return [{
      name: machine.name, observedAt: new Date(observed).toISOString(),
      machineID: typeof machine.machineID === 'string' && uuid.test(machine.machineID) ? machine.machineID : null,
      mountedFilesystems: drives.length,
      lowSpaceFilesystems: drives.filter(drive => drive.free / drive.total < 0.1).length,
      invalidEntries: machine.drives.length - drives.length,
    }];
  });
  const catalogIndexes = Array.isArray(cache.value.catalogs) ? cache.value.catalogs.slice(0, 8).flatMap(index => {
    const readAt = (index?.readAt + 978307200) * 1000;
    if (typeof index?.name !== 'string' || !Number.isFinite(index.readAt) || readAt > now || readAt < 0 ||
        !Array.isArray(index.roots)) return [];
    const asTimestamp = value => (typeof value === 'string' && timestamp.test(value) && Date.parse(value) <= now)
      ? value : null;
    const roots = index.roots.slice(0, 32).filter(root => typeof root?.origin === 'string' && uuid.test(root.origin) &&
      typeof root.root === 'string' && uuid.test(root.root) && integer(root.revision) && [0, 1].includes(root.withdrawn))
      .map(root => ({
        origin: root.origin, root: root.root, revision: root.revision, withdrawn: root.withdrawn === 1,
        observedAt: asTimestamp(root.observedAt), exchangedAt: asTimestamp(root.exchangedAt),
      }));
    return [{
      name: index.name, indexReadAt: new Date(readAt).toISOString(),
      roots, additionalRootsOmitted: index.more === true || index.roots.length > 32,
      invalidEntries: Math.min(index.roots.length, 32) - roots.length,
    }];
  }) : [];
  return { state: 'cached', machines, catalogIndexes, invalidEntries: cache.value.machines.length - machines.length };
}

function catalogs(path, agent) {
  const file = readObservation(path);
  if (file.state !== 'read') return { state: file.state };
  if (!Array.isArray(file.value.catalogs)) return { state: 'invalid-report' };
  const offline = file.value.catalogs.filter(item => item?.kind === 'offlineCatalog');
  const sources = offline.slice(0, 32).map(item => {
    const name = item.name ?? null;
    const jobID = item.maintenanceJobID;
    if (typeof jobID !== 'string') return { name, state: 'maintenance-unassigned' };
    if (item.maintenanceStatusPath) return { name, jobID, state: 'custom-status-source-unread' };
    if (agent.state !== 'current') return { name, jobID, state: 'supervisor-observation-unavailable' };
    const job = agent.jobs.find(candidate => candidate.id === jobID);
    if (job) return { name, state: 'job-observed', observedAt: agent.observedAt, job, deferredAt: job.deferredAt };
    const runID = Object.hasOwn(agent.removedJobHolds, jobID) ? agent.removedJobHolds[jobID] : null;
    return { name, jobID, runID, state: runID ? 'removed-job-holds-admission' : 'job-unobserved' };
  });
  return { state: 'observations', sources, omittedSources: offline.length - sources.length };
}

function releases(path) {
  const config = readObservation(path);
  if (config.state !== 'read') return { state: config.state };
  const manifestPath = config.value.releaseManifestPath;
  if (typeof manifestPath !== 'string' || !isAbsolute(manifestPath)) return { state: 'manifest-unconfigured' };
  const manifest = readObservation(manifestPath);
  if (manifest.state !== 'read') return { state: manifest.state };
  const { schema, components } = manifest.value;
  if (schema !== 1 || !components || typeof components !== 'object' || Array.isArray(components) ||
      !Object.values(components).every(component => typeof component?.version === 'string' && component.version.length &&
        /^[0-9a-f]{40}$/.test(component.sourceCommit) && /^[0-9a-f]{64}$/.test(component.artifactSha256))) {
    return { state: 'invalid-report' };
  }
  const published = components.darkmesh?.statusSchemasPublished;
  const accepted = components['server-monitor']?.darkmeshStatusSchemasAccepted;
  const listsKnown = [published, accepted].every(list => Array.isArray(list) && list.length && list.every(integer));
  return {
    state: 'packaged-declarations',
    packagedStatusCompatibility: listsKnown ? published.every(schema => accepted.includes(schema)) : null,
    darkmeshPostureStateFormat: components.darkmesh?.postureStateFormat ?? null,
    previousDarkmeshPostureStateFormat: components.darkmesh?.previousPackage?.postureStateFormat ?? null,
    componentRevisions: Object.fromEntries(Object.entries(components).map(([id, component]) => [id, component.sourceCommit])),
    choamOfflineCatalogFormats: components.choam?.catalogFormats ?? null,
    previousChoamOfflineCatalogFormats: components.choam?.previousPackage?.catalogFormats ?? null,
    supervisorConfigSchemasAccepted: components['server-monitor']?.supervisorConfigSchemasAccepted ?? null,
    previousSupervisorConfigSchemasAccepted: components['server-monitor']?.previousPackage?.supervisorConfigSchemasAccepted ?? null,
    previousMonitorStatusSchemasAccepted: components['server-monitor']?.previousPackage?.darkmeshStatusSchemasAccepted ?? null,
    previousArtifactPins: Object.fromEntries(Object.entries(components).flatMap(([id, component]) => {
      const previous = component.previousPackage;
      if (!previous || typeof previous.version !== 'string' || !/^[0-9a-f]{64}$/.test(previous.artifactSha256)) return [];
      return [[id, { version: previous.version, sha256: previous.artifactSha256, eligibility: 'unverified' }]];
    })),
  };
}

function postureFiles(home) {
  const directory = join(home, '.config', 'darkmesh');
  const policyPath = process.env.DARKMESH_ENFORCED_POSTURE_FILE || join(directory, 'posture-enforced.json');
  const lockPath = process.env.DARKMESH_POSTURE_LOCK || join(directory, 'posture.apply.lock');
  return {
    policy: isAbsolute(policyPath) ? readObservation(policyPath) : { state: 'invalid-path' },
    transition: isAbsolute(lockPath) ? readObservation(lockPath + '.transition.json') : { state: 'invalid-path' },
  };
}

function postureCompatibility(format, policy) {
  if (policy.state !== 'read' || policy.value.schema !== 1 || format !== 'legacy-split') return 'unverified';
  if (['selectedProfile', 'generation', 'hostProtectTailscale'].some(key => Object.hasOwn(policy.value, key))) {
    return 'unsupported-atomic-posture-state';
  }
  return 'no-atomic-posture-fields-observed';
}

function releasePreflight(agent, transfers, catalog, release, posture, networkReport, supervisorConfig) {
  const reasons = [];
  const unknown = [];
  if (agent.state !== 'current' || !agent.configLoaded) unknown.push('supervisor-observation-unavailable');
  if (agent.jobs?.some(job => job.running)) reasons.push('scheduled-work-active');
  if (agent.jobs?.some(job => job.terminationUncertain || (!job.running && job.runID)) ||
      Object.keys(agent.removedJobHolds ?? {}).length) reasons.push('scheduled-ownership-unresolved');
  if (transfers.sources?.some(source => source.counts?.running > 0)) reasons.push('transfer-active');
  if (transfers.sources?.some(source => source.counts?.pending > 0)) reasons.push('transfer-queued');
  if (transfers.state !== 'observations' || transfers.omittedSources > 0 ||
      transfers.sources.some(source => source.state !== 'current')) unknown.push('transfer-observation-incomplete');
  if (catalog.state !== 'observations' || catalog.omittedSources > 0 ||
      catalog.sources.some(source => !['job-observed', 'maintenance-unassigned'].includes(source.state))) {
    unknown.push('catalog-maintenance-observation-incomplete');
  }
  if (posture.transition.value?.state === 'applying' || (posture.transition.value?.strictCleanupRequired === true &&
      posture.transition.value?.state !== 'converged')) reasons.push('posture-transition-needs-recovery');
  if (!['missing', 'read'].includes(posture.transition.state) ||
      (posture.transition.state === 'read' && posture.transition.value.schema !== 1)) {
    unknown.push('posture-transition-observation-unavailable');
  }
  const packaged = postureCompatibility(release.darkmeshPostureStateFormat, posture.policy);
  const rollback = postureCompatibility(release.previousDarkmeshPostureStateFormat, posture.policy);
  const configuredCatalogWork = catalog.sources?.some(source => source.state !== 'maintenance-unassigned');
  const catalogCompatibility = formats => {
    if (!Array.isArray(formats) || !configuredCatalogWork) return null;
    return formats.length === 0 ? false : null;
  };
  const readsSchema = (accepted, schema) => Array.isArray(accepted) && accepted.length &&
    accepted.every(item => Number.isSafeInteger(item) && item > 0) && Number.isSafeInteger(schema) && schema > 0
    ? accepted.includes(schema) : null;
  const configSchema = supervisorConfig.state === 'read' ? supervisorConfig.value.schema : null;
  const assessment = (compatibility, checks) => {
    const blockers = [...reasons];
    const missing = [...unknown];
    for (const [kind, compatible] of Object.entries(checks)) {
      if (compatible === false) blockers.push(`${kind}-incompatible`);
      if (compatible === null) missing.push(`${kind}-compatibility-unverified`);
    }
    if (compatibility === 'unsupported-atomic-posture-state') blockers.push(compatibility);
    return {
      state: blockers.length ? 'blocked-by-observed-evidence' : 'unverified',
      blockers,
      unknown: missing,
      postureStateCompatibility: compatibility,
      persistentStateCompatibility: 'unverified',
    };
  };
  return {
    packagedUpgrade: assessment(packaged, {
      'packaged-status': release.packagedStatusCompatibility ?? null,
      'choam-offline-catalog': catalogCompatibility(release.choamOfflineCatalogFormats),
      'supervisor-config': readsSchema(release.supervisorConfigSchemasAccepted, configSchema),
    }),
    previousDarkmeshRollback: assessment(rollback, { 'darkmesh-status': null }),
    previousChoamRollback: assessment(null, {
      'choam-offline-catalog': catalogCompatibility(release.previousChoamOfflineCatalogFormats),
    }),
    previousServerMonitorRollback: assessment(null, {
      'darkmesh-status': readsSchema(release.previousMonitorStatusSchemasAccepted, networkReport.statusSchema),
      'supervisor-config': readsSchema(release.previousSupervisorConfigSchemasAccepted, configSchema),
    }),
  };
}

function evidenceContract(now, networkReport, agent, transfers, storageReport, release) {
  const observation = (component, type, fields = {}) => ({
    component, type, machineId: null, observedAt: null, validUntil: null,
    sourceRevision: null, policyGeneration: null, failureReason: null, state: 'unknown', value: null,
    ...fields,
  });
  const current = report => ({
    observedAt: typeof report.observedAt === 'string' && timestamp.test(report.observedAt) &&
      Date.parse(report.observedAt) <= now ? report.observedAt : null,
    validUntil: report.validUntil ?? null,
    state: report.state === 'current' ? 'observed' : 'unknown',
    failureReason: report.state === 'current' ? null : report.state,
  });
  const networkEvidence = current(networkReport);
  const containmentObserved = Boolean(networkReport.containmentObservedAt);
  const observations = [
    observation('darkmesh', 'internet-availability', {
      ...networkEvidence, machineId: networkReport.machineId ?? null, value: networkReport.internetAvailable ?? null,
    }),
    observation('darkmesh', 'transfer-containment', {
      machineId: networkReport.machineId ?? null,
      observedAt: networkReport.containmentObservedAt ?? null,
      validUntil: networkReport.containmentValidUntil ?? null,
      policyGeneration: networkReport.containmentPolicyDigest ? {
        kind: 'configuration-sha256', value: networkReport.containmentPolicyDigest,
      } : null,
      state: containmentObserved ? 'observed' : 'unknown',
      failureReason: containmentObserved ? null : networkEvidence.failureReason ?? 'containment-unverified',
      value: containmentObserved ? networkReport.containment : null,
    }),
    observation('infrastructure-agent', 'scheduled-work', {
      ...current(agent), value: agent.jobs ? {
        jobs: agent.jobs, removedJobHolds: agent.removedJobHolds,
      } : null,
    }),
  ];
  for (const queue of transfers.sources ?? []) {
    observations.push(observation('configured-transfer-source', 'queue-counts', {
      ...current(queue), label: queue.label, value: queue.counts,
    }));
  }
  for (const machine of storageReport.machines ?? []) {
    observations.push(observation('server-monitor', 'mounted-filesystem-counts', {
      machineId: machine.machineID?.toLowerCase() ?? null, observedAt: machine.observedAt, state: 'historical',
      value: { mountedFilesystems: machine.mountedFilesystems, lowSpaceFilesystems: machine.lowSpaceFilesystems },
    }));
  }
  for (const index of storageReport.catalogIndexes ?? []) {
    for (const root of index.roots) {
      observations.push(observation('sietch-via-choam', 'published-catalog-root', {
        originId: root.origin.toLowerCase(), rootId: root.root.toLowerCase(),
        observedAt: root.observedAt, sourceRevision: { kind: 'catalog-revision', value: root.revision },
        state: 'historical', value: { withdrawn: root.withdrawn, exchangedAt: root.exchangedAt },
      }));
    }
  }
  for (const [component, revision] of Object.entries(release.componentRevisions ?? {})) {
    observations.push(observation(component, 'packaged-release', {
      sourceRevision: { kind: 'git-commit', value: revision }, state: 'declared',
    }));
  }
  return { schema: 1, observations };
}

export function doctorCommand() {
  const now = Date.now();
  const home = homedir();
  const support = join(home, 'Library', 'Application Support', 'ServerMonitor');
  const config = join(home, '.config', 'server-monitor');
  const isolatedRoot = process.env.SERVERMONITOR_INFRASTRUCTURE_ROOT;
  const supervisorConfig = !isolatedRoot || isAbsolute(isolatedRoot)
    ? readObservation(join(isolatedRoot || config, 'infrastructure-agent.json')) : { state: 'invalid-path' };
  const configuredStatusPath = supervisorConfig.value?.statusFile;
  const defaultStatusPath = isolatedRoot ? join(isolatedRoot, 'status.json') : join(support, 'infrastructure-agent-status.json');
  const statusPath = typeof configuredStatusPath === 'string' && configuredStatusPath.startsWith('~/')
    ? join(home, configuredStatusPath.slice(2)) : configuredStatusPath ?? defaultStatusPath;
  const agent = typeof statusPath === 'string' && isAbsolute(statusPath)
    ? supervisor(statusPath, now) : { state: 'invalid-path' };
  const transfers = queues(join(config, 'transfers.json'), home, now);
  const catalog = catalogs(join(config, 'storage.json'), agent);
  const release = releases(join(config, 'versions.json'));
  const networkReport = network(now);
  const storageReport = storage(join(support, 'StorageCache', 'observations.json'), now);
  console.log(JSON.stringify({
    schema: 1,
    capturedAt: new Date(now).toISOString(),
    network: networkReport,
    supervisor: agent,
    transfers,
    storage: storageReport,
    catalogs: catalog,
    releases: release,
    evidence: evidenceContract(now, networkReport, agent, transfers, storageReport, release),
    releasePreflight: releasePreflight(agent, transfers, catalog, release, postureFiles(home), networkReport, supervisorConfig),
  }, null, 2));
}
