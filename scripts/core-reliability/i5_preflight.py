"""I5A on the selected Mac. Only the verified offline provider double may run."""
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile

HERE = Path(__file__).resolve().parent
NATIVE = HERE.parents[1] / 'native'
sys.path[:0] = [str(HERE), str(NATIVE / 'scripts')]
import audit
import release
from release import require

PAIR = NATIVE / 'target/i5b-7dcccc2d'
CAPS = NATIVE / 'examples/coordinate/worker-capabilities.json'
MANIFEST = '966f19d635d8dd11ccd7c200e4300d43fd04b2acbe93c83db721d845dced3d04'
METHODS = {'v1.' + name for name in (
    'health history stop probe start save_team provider_registry discovery_open discovery_send discovery_read '
    'design_propose design_decide team_propose design_start_plan snapshot approve_plan '
    'execution_report task_workspaces task_diff events cancel').split()}
CLIS = ('codex', 'claude', 'agy')
BUDGET_CAPS = dict(version=1, min_calls=1, max_calls=1024, min_auto_retries=0, max_auto_retries=1024)
# The reviewed I5B shape for the rehearsal only. It grants no live allowance.
RUN_BUDGET = dict(max_calls=10, max_auto_retries=0)


def verify_pair(pair):
    manifest = pair / 'SHA256SUMS'
    require(not pair.is_symlink() and not manifest.is_symlink())
    raw = manifest.read_bytes()
    require(hashlib.sha256(raw).hexdigest() == MANIFEST)
    # The approved manifest binds the paths as well as the contents.
    rows = raw.decode().splitlines()
    hashes = {}
    require(len(rows) == 14)
    for row in rows:
        digest, name = row.split('  ', 1)
        hashes[name] = digest
        file = pair / name
        require(file.resolve() == file and file.is_file() and release.sha(file) == digest)
    return hashes


def locate(name, dirs):
    # Match provider.rs binary() precedence, including a non-executable first hit.
    files = {}
    for source, folder in dirs:
        path = folder / name
        if path.is_file():
            files.setdefault(path, source)
    if not files:
        return dict(source='missing', executable=False, candidates=0)
    first = next(iter(files))
    return dict(source=files[first], executable=os.access(first, os.X_OK), candidates=len(files))


def inventory():
    home = Path.home()
    dirs = [('user_bin', home / '.local/bin'), ('homebrew', Path('/opt/homebrew/bin')),
            ('local_bin', Path('/usr/local/bin'))]
    dirs.extend(('path', Path(d)) for d in os.get_exec_path() if Path(d).is_absolute())
    dirs.extend(('nvm', d) for d in sorted((home / '.nvm/versions/node').glob('*/bin')))
    return {name: locate(name, dirs) for name in CLIS}


def project_hash(project):
    rows = {}
    for path in project.iterdir():
        require(not path.is_symlink() and path.is_file())
        rows[path.name] = release.sha(path)
    encoded = json.dumps(rows, sort_keys=True, separators=(',', ':')).encode()
    return hashlib.sha256(encoded).hexdigest()


def check_health(info):
    require(info.get('running') == 0 and METHODS <= set(info.get('methods', [])))
    require(info.get('worker_capabilities') == json.loads(CAPS.read_text()))
    require(info.get('run_budget_capabilities') == BUDGET_CAPS)
    caps = info['worker_capabilities']
    require(caps['version'] == 1 and set(CLIS) <= set(caps['providers']))
    require({'worker_tools', 'isolated_workspace', 'context_compaction'} <= set(caps['features']))
    bounds = caps['limits']
    for key, value in [('calls', 4), ('timeout_seconds', 60), ('worker_bytes', 65536)]:
        require(bounds['min_' + key] <= value <= bounds['max_' + key])


def fixture_policy():
    return dict(workspace='isolated', worker_context='task', max_parallel=2, max_worker_bytes=65536,
                worker_tools=dict(max_calls=4, timeout_seconds=60,
                                  versions={'claude': 'offline 1.0', 'agy': 'offline 1.0'}),
                run_budget=dict(RUN_BUDGET))


def check_plan(policy):
    require(not policy.get('worker_artifacts') and not policy.get('provider_limits'))
    require(all(policy.get(key) == value for key, value in fixture_policy().items()))


def rehearsal(core, team):
    # An independent synthetic run tests plan serialization only. Never approve it.
    job = core.job('trial', goal='sum')
    job.update(team=team, execution_policy=fixture_policy())
    run = core.rpc('start', **job)['id']
    core.gate(run)
    check_plan(core.rpc('snapshot', id=run)['gate']['execution_policy'])
    # Only the Lead's planning call is reserved before approval. No automatic retry is ever available.
    usage = core.rpc('execution_report', id=run)['run_budget']
    require(usage == dict(calls_reserved=1, auto_retries_reserved=0,
                          remaining_calls=RUN_BUDGET['max_calls'] - 1, remaining_auto_retries=0))
    core.rpc('cancel', id=run)
    core.status(run, 'cancelled')
    require(core.pids() and not any((core.home / name / 'pids').exists()
                                    for name in ('.claude', '.gemini')))


def inspect_service(core):
    core.boot()  # release.service verifies the socket, PID, executable and protocol.
    info = core.rpc('health')
    check_health(info)
    project = Path(core.job('prepare')['project'])
    before = project_hash(project)
    team = core.team
    require([(a['role'], a['provider']) for a in team] == [
        ('lead', 'codex'), ('worker', 'claude'), ('worker', 'agy'), ('reviewer', 'codex')])
    for worker, scope in zip(team[1:3], ('a.js', 'b.js')):
        worker.update(permission='edit', scope=scope)
    require(all(a['connection'] == 'cli' and not a.get('fallback_clis')
                and not a.get('fallback_workers') for a in team))
    core.rpc('save_team', name='Trial', team=team)
    thread = core.rpc('discovery_open', project=str(project), provider='codex', key='offline')
    require(thread['version'] == 0 and not thread['replayed'])
    roster = core.rpc('provider_registry', thread=thread['thread'], preset='Trial')
    require(roster['lead_matches'] and len(roster['profiles']) == len(team))
    for agent, profile in zip(team, roster['profiles']):
        primary = profile['primary']
        require(primary['provider'] == agent['provider'] and primary['installed'] is True)
        require(primary['auth_evidence'] == 'unknown' and primary['quota'] is None)
        require(not profile['fallback_workers'] and not profile['fallback_clis'])
        require(all(profile[k] == agent[k] for k in ('name', 'role', 'permission', 'scope')))
    require(core.rpc('history') == [] and not core.pids())
    rehearsal(core, team)
    core.stop()
    require(project_hash(project) == before)
    return dict(protocol=info['protocol'], capability_version=info['worker_capabilities']['version'],
                project_sha256=before, profiles=len(team), registry_launches=0,
                fixture_plan='cancelled_before_approval', editor_launches=0,
                run_budget=dict(RUN_BUDGET, plan_calls_reserved=1))


def main():
    require(len(sys.argv) == 1 and sys.platform == 'darwin' and os.geteuid() != 0)
    os.umask(0o077)
    pins = verify_pair(PAIR)
    candidates = inventory()  # File metadata only. Never pass these paths to the daemon.
    digest = pins['./omni-core']
    image = (PAIR / 'offline-cli').read_bytes()
    require(hashlib.sha256(image).hexdigest() == pins['./offline-cli'])
    with tempfile.TemporaryDirectory(dir='/private/tmp', prefix='i5a-') as tmp:
        root = Path(tmp)
        release.stage(PAIR / 'omni-core', root / 'core', digest)
        with release.service(root, 'offline', image) as core:
            result = inspect_service(core)
    require(not root.exists())
    verify_pair(PAIR)
    print(json.dumps(dict(scope='I5A_offline', manifest_sha256=MANIFEST, core_sha256=digest,
                          host_inventory=candidates, disposable_service=result, cleanup=True,
                          live_probes=0, live_calls=0, i5b_authorized=False,
                          distribution_ready=False), sort_keys=True, indent=2))
    if not all(item['executable'] for item in candidates.values()):
        sys.exit('Incomplete local CLI inventory. I5B remains blocked.')


if __name__ == '__main__':
    main()
