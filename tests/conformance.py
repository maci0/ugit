#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Git is a test oracle only. All mutations stay under .scratch/owned temp dirs."""
import argparse
import hashlib
import http.server
import os
import random
from pathlib import Path
import subprocess
import tempfile
import threading
import zlib

ROOT = Path(__file__).resolve().parents[1]
LOG_FORMAT = 'sha:%H%x1Dauthor:%an%x1Ddate:%ct%x1Dsubject:%s%x1Dmessage:%b%x1E'
REF_FORMAT = '%(if)%(*objecttype)%(then)%(*objecttype) %(*objectname)%(else)%(objecttype) %(objectname)%(end) %(refname)'


def run(argv, *, env=None, input_bytes=None):
    if Path(argv[0]).name == 'ugit':
        env = dict(os.environ if env is None else env, PATH='/nonexistent')
    return subprocess.run([str(x) for x in argv], input=input_bytes, capture_output=True, env=env, check=False)


def checked(argv, *, env=None, input_bytes=None):
    result = run(argv, env=env, input_bytes=input_bytes)
    if result.returncode:
        raise AssertionError((argv, result.returncode, result.stdout, result.stderr))
    return result.stdout


def compare_at(binary, target, *argv):
    expected = run(['git', '-C', target, *argv])
    actual = run([binary, '-C', target, *argv])
    assert (expected.returncode, expected.stdout) == (actual.returncode, actual.stdout), (argv, expected, actual)


def make_history(directory):
    """Five commits: docs/new.md arrives with the last one, tag v1.1.0 is the boundary of a clone with depth 2."""
    source = directory / 'history'
    checked(['git', 'init', '-b', 'main', source])
    checked(['git', '-C', source, 'config', 'user.name', 'Fixture'])
    checked(['git', '-C', source, 'config', 'user.email', 'fixture@example.invalid'])
    (source / 'src').mkdir()
    (source / 'docs').mkdir()
    (source / 'docs/old.md').write_text('excluded\n')
    revisions = []
    for revision in range(5):
        (source / 'src/main.txt').write_text(f'version {revision}\n')
        if revision == 4:
            (source / 'docs/new.md').write_text('new\n')
        checked(['git', '-C', source, 'add', '.'])
        stamp = f'{1700000000 + revision * 60} +0000'
        env = dict(os.environ, GIT_AUTHOR_DATE=stamp, GIT_COMMITTER_DATE=stamp)
        checked(['git', '-C', source, 'commit', '-m', f'version {revision}'], env=env)
        revisions.append(checked(['git', '-C', source, 'rev-parse', 'HEAD']).decode().strip())
    checked(['git', '-C', source, 'tag', '-a', 'v1.1.0', revisions[3], '-m', 'boundary'])
    checked(['git', 'clone', '--bare', source, directory / 'history.git'])
    return source, revisions


def check_shallow(binary, target):
    describe = ('describe', '--always', '--tags', '--long', '--dirty', '--abbrev=8')
    commands = [
        ('rev-list', 'HEAD', '--count'),
        describe,
        ('merge-base', '--is-ancestor', 'v1.1.0', 'HEAD'),
        ('log', 'v1.1.0..HEAD', f'--format={LOG_FORMAT}', '--max-count=100'),
        ('log', '--oneline', '--stat', '--no-color', '-n', '100'),
        ('show', '--no-color', '--stat', '--patch', '--pretty=tformat:%h %ad %s', '--date=iso-strict', 'v1.1.0^{commit}', '--'),
        ('status', '--porcelain', '-b'),
        ('rev-parse', '--verify', '--quiet', 'v1.1.0~1'),
    ]
    for command in commands:
        compare_at(binary, target, *command)
    checked([binary, '-C', target, 'fsck', '--full'])
    return len(commands) + 1


def check_sparse(binary, source, revisions, target, cone):
    checked(['git', 'clone', source, target])
    checked(['git', '-C', target, 'config', 'user.name', 'Fixture'])
    checked(['git', '-C', target, 'config', 'user.email', 'fixture@example.invalid'])
    if cone:
        checked(['git', '-C', target, 'sparse-checkout', 'set', '--cone', 'src'])
    else:
        checked(['git', '-C', target, 'sparse-checkout', 'set', '--no-cone', '/*', '!/docs/'])

    def unchanged(*paths):
        assert not (target / 'docs').exists()
        flags = checked(['git', '-C', target, 'ls-files', '-v']).decode().splitlines()
        assert [line[2:] for line in flags if line[0] == 'S'] == list(paths), flags
        for command in (('status', '--porcelain'), ('status', '--porcelain', '-b', '--untracked-files=no'),
                        ('describe', '--always', '--tags', '--long', '--dirty'), ('diff', '--name-status', 'HEAD'),
                        ('diff', '--stat', 'HEAD~1'), ('diff', '--quiet')):
            compare_at(binary, target, *command)

    unchanged('docs/new.md', 'docs/old.md')
    checked([binary, '-C', target, 'checkout', '-q', '--', '.'])
    unchanged('docs/new.md', 'docs/old.md')
    checked([binary, '-C', target, 'reset', '--hard', revisions[1]])
    unchanged('docs/old.md')
    checked([binary, '-C', target, 'reset', '--hard', revisions[4]])
    unchanged('docs/new.md', 'docs/old.md')
    checked([binary, '-C', target, 'checkout', '-b', 'topic', revisions[2]])
    unchanged('docs/old.md')
    checked([binary, '-C', target, 'checkout', 'main'])
    (target / 'src/added.txt').write_text('added\n')
    checked([binary, '-C', target, 'add', '-A'])
    checked([binary, '-C', target, 'commit', '-m', 'add beside the excluded files'])
    unchanged('docs/new.md', 'docs/old.md')
    assert checked(['git', '-C', target, 'show', '--name-status', '--format=', 'HEAD']) == b'A\tsrc/added.txt\n'
    checked([binary, '-C', target, 'checkout', 'topic'])
    (target / 'src/topic.txt').write_text('topic\n')
    checked([binary, '-C', target, 'add', '-A'])
    checked([binary, '-C', target, 'commit', '-m', 'topic'])
    checked([binary, '-C', target, 'merge', '--no-ff', 'main'])
    unchanged('docs/new.md', 'docs/old.md')
    assert (target / 'src/added.txt').exists()
    (target / 'src/topic.txt').write_text('stashed\n')
    checked([binary, '-C', target, 'stash', 'push', '-m', 'work'])
    checked([binary, '-C', target, 'stash', 'pop'])
    assert (target / 'src/topic.txt').read_text() == 'stashed\n'
    assert not (target / 'docs').exists()
    checked([binary, '-C', target, 'checkout', '-q', '--', '.'])

    # A file that exists although it is excluded is compared again.
    (target / 'docs').mkdir()
    (target / 'docs/old.md').write_text('edited\n')
    compare_at(binary, target, 'status', '--porcelain')
    (target / 'docs/old.md').unlink()
    (target / 'docs').rmdir()
    checked(['git', '-C', target, 'update-index', '--assume-unchanged', 'src/main.txt'])
    (target / 'src/main.txt').write_text('assumed unchanged\n')
    for command in (('status', '--porcelain'), ('diff', '--stat', 'HEAD~1'), ('describe', '--always', '--tags', '--long', '--dirty')):
        compare_at(binary, target, *command)
    return 60


def check_edits_stay_visible(binary, directory):
    """Index writes and merges must not hide or overwrite an edited file. Its times are set back: they were
    recorded as those of the committed content, which only shows once the index is newer than the file. Every
    edit changes the size, because Git compares only times and sizes."""
    target = directory / 'edits'
    checked(['git', 'init', '-b', 'main', target])
    def git(*argv):
        return checked(['git', '-C', target, *argv])
    def write(name, text):
        (target / name).write_text(text)
        os.utime(target / name, (1700000000, 1700000000))
    git('config', 'user.name', 'Fixture')
    git('config', 'user.email', 'fixture@example.invalid')
    write('a', '1\n')
    write('b', '1\n')
    git('add', '.')
    git('commit', '-m', 'base')
    git('checkout', '-b', 'side')
    write('a', 'side\n')
    git('commit', '-am', 'side')
    git('checkout', 'main')
    write('b', 'changed\n')
    git('commit', '-am', 'main')
    count = 0
    for command in (('restore', '--staged', 'a'), ('reset', '-q', 'HEAD', '--', 'a'), ('read-tree', 'HEAD')):
        write('a', 'mine\n')
        git('add', 'a')
        checked([binary, '-C', target, *command])
        assert checked([binary, '-C', target, 'status', '--porcelain']) == b' M a\n', command
        compare_at(binary, target, 'status', '--porcelain')
        assert run([binary, '-C', target, 'merge', '--no-ff', 'side']).returncode != 0
        assert (target / 'a').read_text() == 'mine\n'
        count += 3
    git('checkout', '--', 'a')
    write('b', 'mine\n')
    checked([binary, '-C', target, 'merge', '--no-ff', 'side'])
    assert ((target / 'a').read_text(), (target / 'b').read_text()) == ('side\n', 'mine\n')
    compare_at(binary, target, 'status', '--porcelain')
    return count + 1


def check_submodule_preserved(binary, directory):
    library = directory / 'submodule-library'
    target = directory / 'submodule-parent'
    for repo in (library, target):
        checked(['git', 'init', '-b', 'main', repo])
        checked(['git', '-C', repo, 'config', 'user.name', 'Fixture'])
        checked(['git', '-C', repo, 'config', 'user.email', 'fixture@example.invalid'])
        (repo / 'file').write_text('initial\n')
        checked(['git', '-C', repo, 'add', 'file'])
        checked(['git', '-C', repo, 'commit', '-m', 'initial'])
    checked(['git', '-C', target, '-c', 'protocol.file.allow=always', 'submodule', 'add', library, 'lib'])
    checked(['git', '-C', target, 'commit', '-am', 'record submodule'])
    (target / 'file').write_text('changed\n')
    compare_at(binary, target, 'status', '--porcelain')
    compare_at(binary, target, 'status', '--porcelain', '--untracked-files=no')
    compare_at(binary, target, 'diff', '--numstat', 'HEAD')
    compare_at(binary, target, 'diff', '--numstat', 'HEAD~1', 'HEAD')
    compare_at(binary, target, 'log', '-1', '--oneline', '--name-only')
    checked([binary, '-C', target, 'add', '-A'])
    assert checked(['git', '-C', target, 'diff', '--cached', '--name-only']) == b'file\n'
    checked([binary, '-C', target, 'add', 'lib'])
    assert checked(['git', '-C', target, 'diff', '--cached', '--name-only']) == b'file\n'
    checked([
        'git', '-C', target / 'lib', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
        'commit', '--allow-empty', '-m', 'advance submodule',
    ])
    compare_at(binary, target, 'status', '--porcelain')
    compare_at(binary, target, 'diff', '--numstat')
    checked([binary, '-C', target, 'add', 'lib'])
    assert checked(['git', '-C', target, 'diff', '--cached', '--name-only']) == b'file\nlib\n'
    return 10


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--binary', type=Path, default=ROOT / 'zig-out/bin/ugit')
    args = parser.parse_args()
    binary = args.binary.resolve()
    (ROOT / '.scratch').mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='conformance-', dir=ROOT / '.scratch') as scratch:
        directory = Path(scratch)
        repo = directory / 'source'
        checked(['git', 'init', '-b', 'main', repo])
        def git(*argv):
            return checked(['git', '-C', repo, *argv])
        git('config', 'user.name', 'Fixture')
        git('config', 'user.email', 'fixture@example.invalid')
        (repo / '.gitignore').write_text('ignored/\n*.tmp\n')
        (repo / 'tracked').write_text('hello\n')
        (repo / 'src').mkdir()
        (repo / 'src/code.zig').write_text('const value = 1;\n')
        git('add', '.')
        git('commit', '-m', 'first')
        git('tag', 'v1.0.0')
        initial = git('rev-parse', 'HEAD').strip()
        for i in range(12):
            (repo / 'tracked').write_text(('hello\n' * 200) + str(i) + '\n')
            git('add', 'tracked')
            git('commit', '-m', f'change {i}', '-m', 'body\nline two')
        git('tag', '-a', 'v1.1.0', '-m', 'release')
        checked(['git', '-C', repo, 'tag', '-a', 'v1.1.1', '-m', 'newer annotated alias'], env=dict(os.environ, GIT_COMMITTER_DATE='1900000000 +0000'))
        git('branch', 'other', initial.decode())
        checked(['git', 'clone', '--bare', repo, directory / 'remote.git'])
        git('remote', 'add', 'origin', str(directory / 'remote.git'))
        git('fetch', 'origin')
        git('gc', '--prune=now')
        worktree_repo = directory / 'linked-worktree'
        git('worktree', 'add', '-b', 'linked', str(worktree_repo), 'main')
        assert checked([binary, '-C', worktree_repo, 'rev-parse', 'HEAD']) == git('rev-parse', 'HEAD')
        assert checked([binary, '-C', worktree_repo, 'rev-parse', '--git-dir']) == checked(['git', '-C', worktree_repo, 'rev-parse', '--git-dir'])
        assert checked([binary, '-C', worktree_repo, 'rev-parse', '--git-common-dir']) == checked(['git', '-C', worktree_repo, 'rev-parse', '--git-common-dir'])
        assert checked([binary, '-C', worktree_repo, 'status', '--porcelain']) == b''
        total = 4
        incomplete = directory / 'incomplete-metadata'
        (incomplete / '.git').mkdir(parents=True)
        (incomplete / 'working-files').mkdir()
        isolated_env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(directory), GIT_OPTIONAL_LOCKS='0')
        for status_args in (
            ('--porcelain', '--untracked-files=normal'),
            ('--porcelain=v2', '--branch', '--no-ahead-behind', '--untracked-files=normal'),
        ):
            expected = run(['git', '-C', incomplete, 'status', *status_args], env=isolated_env)
            actual = run([binary, '-C', incomplete, 'status', *status_args], env=isolated_env)
            assert expected.returncode == actual.returncode == 128
            assert b'not a git repository' in actual.stderr
            total += 1
        nested_incomplete = repo / 'nested-incomplete'
        (nested_incomplete / '.git').mkdir(parents=True)
        assert checked([binary, '-C', nested_incomplete, 'rev-parse', '--show-toplevel']) == git(
            'rev-parse', '--show-toplevel'
        )
        (nested_incomplete / '.git').rmdir()
        nested_incomplete.rmdir()
        total += 1
        gc_repo = directory / 'gc'
        checked(['git', 'init', gc_repo])
        gc_cmd = [binary, '-C', gc_repo]
        gc_oracle = ['git', '-C', gc_repo]
        (gc_repo / 'one').write_bytes(b'one')
        (gc_repo / 'two').write_bytes(b'two')
        one = checked([*gc_cmd, 'hash-object', '-w', 'one']).strip().decode()
        two = checked([*gc_cmd, 'hash-object', '-w', 'two']).strip().decode()
        object_dir = gc_repo / '.git/objects'
        loose = [object_dir / oid[:2] / oid[2:] for oid in (one, two)]
        loose_payloads = [path.read_bytes() for path in loose]
        system_config = directory / 'gc-system.config'
        global_config = directory / 'gc-global.config'
        system_config.write_text('[gc]\n\tauto = 1\n')
        global_config.write_text('[gc]\n\tauto = 1\n\tauto = 0\n')
        gc_env = dict(os.environ, GIT_CONFIG_SYSTEM=str(system_config),
                      GIT_CONFIG_GLOBAL=str(global_config), GIT_CONFIG_NOSYSTEM='0')
        checked([*gc_cmd, 'gc', '--auto'], env=gc_env)
        assert all(path.is_file() for path in loose)
        checked([*gc_oracle, 'config', 'gc.auto', '1'])
        checked([*gc_cmd, '-c', 'gc.auto=1', '-c', 'GC.AUTO=0', 'gc', '--auto'])
        assert all(path.is_file() for path in loose)
        checked([*gc_cmd, '-c', 'gc.auto=2', 'gc', '--auto'])
        assert all(path.is_file() for path in loose)
        gc_lock = object_dir / 'ugit-gc.lock'
        gc_lock.write_bytes(b'other collector')
        checked([*gc_cmd, 'gc', '--auto'], env=gc_env)
        assert gc_lock.read_bytes() == b'other collector'
        assert all(path.is_file() for path in loose)
        assert not list((object_dir / 'pack').glob('*.pack'))
        gc_lock.unlink()
        total += 1
        checked([*gc_cmd, 'gc', '--auto'], env=gc_env)
        assert all(not path.exists() for path in loose)
        indexes = list((object_dir / 'pack').glob('*.idx'))
        assert len(indexes) == 1
        checked([*gc_oracle, 'verify-pack', indexes[0]])
        for oid, payload in ((one, b'one'), (two, b'two')):
            assert checked([*gc_cmd, 'cat-file', '-p', oid]) == payload
            assert checked([*gc_oracle, 'cat-file', '-p', oid]) == payload
        checked([*gc_cmd, 'gc', '--auto'])
        assert len(list((object_dir / 'pack').glob('*.idx'))) == 1
        pack_file = indexes[0].with_suffix('.pack')
        before = pack_file.stat()
        for path, payload in zip(loose, loose_payloads):
            path.write_bytes(payload)
        checked([*gc_cmd, 'gc', '--auto'])
        assert all(not path.exists() for path in loose)
        after = pack_file.stat()
        assert (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns)
        assert list((object_dir / 'pack').glob('*.idx')) == indexes
        loose[0].write_bytes(loose_payloads[0])
        (gc_repo / 'three').write_bytes(b'three')
        three = checked([*gc_cmd, 'hash-object', '-w', 'three']).strip().decode()
        checked([*gc_cmd, 'gc', '--auto'])
        assert not loose[0].exists()
        assert not (object_dir / three[:2] / three[2:]).exists()
        assert checked([*gc_oracle, 'cat-file', '-p', three]) == b'three'
        assert len(list((object_dir / 'pack').glob('*.idx'))) == 2
        for batch in range(6):
            for slot in range(2):
                name = f'pack-{batch}-{slot}'
                (gc_repo / name).write_text(name)
                checked([*gc_cmd, 'hash-object', '-w', name])
            checked([*gc_cmd, 'gc', '--auto'])
        previous_indexes = set((object_dir / 'pack').glob('*.idx'))
        assert len(previous_indexes) == 8
        loose[0].write_bytes(loose_payloads[0])
        fresh_payload = b'fresh' + b'\0\xff\x01' * 20_000 + b'metadata' + bytes(range(24)) * 2500 + b'end'
        (gc_repo / 'fresh').write_bytes(fresh_payload)
        fresh = checked([*gc_oracle, 'hash-object', '-w', 'fresh']).strip().decode()
        checked([*gc_cmd, 'gc', '--auto'])
        assert not loose[0].exists()
        assert not (object_dir / fresh[:2] / fresh[2:]).exists()
        new_indexes = set((object_dir / 'pack').glob('*.idx')) - previous_indexes
        assert len(new_indexes) == 1
        fresh_index = next(iter(new_indexes))
        assert fresh_index.with_suffix('.pack').stat().st_size < len(fresh_payload)
        pack_report = checked([*gc_oracle, 'verify-pack', '-v', fresh_index])
        assert pack_report.startswith(fresh.encode() + b' ') and one.encode() not in pack_report
        assert run([*gc_cmd, 'gc']).returncode == 128
        total += 25
        pipeline_repo = directory / 'gc-pipeline'
        checked(['git', 'init', pipeline_repo])
        pipeline_cmd = [binary, '-C', pipeline_repo]
        pipeline_objects = pipeline_repo / '.git/objects'
        pipeline_oids = []
        for i in range(4):
            name = f'object-{i}'
            payload = bytes([i]) * (2 * 1024 * 1024)
            if i == 2:
                period = random.Random(19).randbytes(1021)
                payload = (period * (len(payload) // len(period) + 1))[:len(payload)]
            if i == 3:
                period = random.Random(17).randbytes(32768)
                payload = payload[:1024 * 1024] + period * 32
            (pipeline_repo / name).write_bytes(payload)
            pipeline_oids.append(checked(['git', '-C', pipeline_repo, 'hash-object', '-w', name]).strip().decode())
        loose_in_scan_order = [entry for shard in pipeline_objects.iterdir()
                               if shard.is_dir() and len(shard.name) == 2
                               for entry in shard.iterdir() if len(entry.name) == 38]
        damaged = loose_in_scan_order[1]
        original_loose = {path: path.read_bytes() for path in loose_in_scan_order}
        damaged.chmod(0o644)
        damaged.write_bytes(b'invalid loose object')
        assert run([*pipeline_cmd, '-c', 'gc.auto=1', 'gc', '--auto']).returncode == 128
        assert all(path.is_file() for path in loose_in_scan_order)
        assert not list((pipeline_objects / 'pack').glob('*.idx'))
        damaged.write_bytes(original_loose[damaged])
        checked([*pipeline_cmd, '-c', 'gc.auto=1', 'gc', '--auto'])
        pipeline_indexes = list((pipeline_objects / 'pack').glob('*.idx'))
        assert len(pipeline_indexes) == 1
        assert all(not (pipeline_objects / oid[:2] / oid[2:]).exists() for oid in pipeline_oids)
        pipeline_report = checked(['git', '-C', pipeline_repo, 'verify-pack', '-v', pipeline_indexes[0]])
        assert all(oid.encode() in pipeline_report for oid in pipeline_oids)
        assert pipeline_indexes[0].with_suffix('.pack').stat().st_size < 128 * 1024
        installed_index = pipeline_indexes[0]
        installed_pack = installed_index.with_suffix('.pack')
        installed_index.rename(directory / 'stashed-pipeline.idx')
        installed_pack.rename(directory / 'stashed-pipeline.pack')
        for path, data in original_loose.items():
            path.write_bytes(data)
        index_lock = installed_index.with_suffix('.idx.lock')
        index_lock.write_bytes(b'held')
        assert run([*pipeline_cmd, '-c', 'gc.auto=1', 'gc', '--auto']).returncode == 128
        assert index_lock.read_bytes() == b'held' and not installed_pack.exists()
        assert all(path.is_file() for path in loose_in_scan_order)
        total += 9
        delta_repo = directory / 'gc-delta'
        checked(['git', 'init', delta_repo])
        delta_cmd = [binary, '-C', delta_repo]
        delta_seeds = [random.Random(seed).randbytes(1024 * 1024) for seed in (127, 128)]
        delta_oids = []
        delta_payloads = []
        for i in range(6):
            name = f'version-{i}'
            seed = delta_seeds[i % 2]
            middle = len(seed) // 2
            payload = seed[:middle] + bytes([i]) * (i * 1024) + seed[middle:]
            delta_payloads.append(payload)
            (delta_repo / name).write_bytes(payload)
            delta_oids.append(checked([*delta_cmd, 'hash-object', '-w', name]).strip().decode())
        checked([*delta_cmd, '-c', 'gc.auto=1', 'gc', '--auto'])
        delta_index, = (delta_repo / '.git/objects/pack').glob('*.idx')
        assert delta_index.with_suffix('.pack').stat().st_size < 2 * len(delta_seeds[0]) + 64 * 1024
        delta_report = checked(['git', '-C', delta_repo, 'verify-pack', '-v', delta_index])
        assert all(oid.encode() in delta_report for oid in delta_oids)
        for oid, payload in zip(delta_oids, delta_payloads):
            assert checked([*delta_cmd, 'cat-file', '-p', oid]) == payload
        total += 9
        # All interior probes shift. The trailing probe straddles a stored block.
        shifted_repo = directory / 'gc-offsets'
        checked(['git', 'init', shifted_repo])
        shifted_cmd = [binary, '-C', shifted_repo]
        original = random.Random(149).randbytes(65535 + 310)
        shifted_objects = {}
        for distance in (0, 3, 9, 17):
            content = (original[:4096] + b'x' * distance + original[4096:60000]
                       + original[60000 + distance:])
            (shifted_repo / 'edited').write_bytes(content)
            oid = checked([*shifted_cmd, 'hash-object', '-w', 'edited']).strip().decode()
            shifted_objects[oid] = content
        checked([*shifted_cmd, '-c', 'gc.auto=1', 'gc', '--auto'])
        shifted_index, = (shifted_repo / '.git/objects/pack').glob('*.idx')
        checked(['git', '-C', shifted_repo, 'verify-pack', shifted_index])
        assert shifted_index.with_suffix('.pack').stat().st_size < len(original) + 4096
        for oid, content in shifted_objects.items():
            assert checked([*shifted_cmd, 'cat-file', '-p', oid]) == content
        total += 5
        # Different header lengths plus a second insertion defeat both alignments.
        resized_repo = directory / 'gc-resized'
        checked(['git', 'init', resized_repo])
        resized_cmd = [binary, '-C', resized_repo]
        resized_objects = {}
        for distance in (0, 3, 9, 17):
            content = (b'x' * distance + original[:60000] + b'y' * distance + original[60000:])
            (resized_repo / 'edited').write_bytes(content)
            oid = checked([*resized_cmd, 'hash-object', '-w', 'edited']).strip().decode()
            resized_objects[oid] = content
        checked([*resized_cmd, '-c', 'gc.auto=1', 'gc', '--auto'])
        resized_index, = (resized_repo / '.git/objects/pack').glob('*.idx')
        checked(['git', '-C', resized_repo, 'verify-pack', resized_index])
        assert resized_index.with_suffix('.pack').stat().st_size < len(original) + 4096
        for oid, content in resized_objects.items():
            assert checked([*resized_cmd, 'cat-file', '-p', oid]) == content
        total += 5
        small_delta_repo = directory / 'gc-small-delta'
        checked(['git', 'init', small_delta_repo])
        small_delta_cmd = [binary, '-C', small_delta_repo]
        small_delta_seed = random.Random(129).randbytes(16 * 1024)
        small_delta_oids = []
        for i in range(6):
            name = f'version-{i}'
            (small_delta_repo / name).write_bytes(bytes([i]) + small_delta_seed[1:])
            small_delta_oids.append(checked([*small_delta_cmd, 'hash-object', '-w', name]).strip().decode())
        checked([*small_delta_cmd, '-c', 'gc.auto=1', 'gc', '--auto'])
        small_delta_index, = (small_delta_repo / '.git/objects/pack').glob('*.idx')
        assert small_delta_index.with_suffix('.pack').stat().st_size < len(small_delta_seed) + 1024
        small_delta_report = checked(['git', '-C', small_delta_repo, 'verify-pack', '-v', small_delta_index])
        assert all(oid.encode() in small_delta_report for oid in small_delta_oids)
        total += 3
        # Cross multiple directory batches and a 16 KiB reader refill in one shard.
        dense_repo = directory / 'gc-dense'
        checked(['git', 'init', dense_repo])
        dense_objects = dense_repo / '.git/objects'
        dense_shard = dense_objects / 'ab'
        dense_shard.mkdir()
        dense_oids = set()
        for i in range(200000):
            canonical = b'blob 4\0' + i.to_bytes(4, 'big')
            digest = hashlib.sha1(canonical).hexdigest()
            if digest.startswith('ab'):
                dense_oids.add(digest)
                (dense_shard / digest[2:]).write_bytes(zlib.compress(canonical))
                if len(dense_oids) == 300:
                    break
        assert len(dense_oids) == 300
        dense_cmd = [binary, '-C', dense_repo]
        checked([*dense_cmd, '-c', 'gc.auto=300', 'gc', '--auto'])
        assert len(list(dense_shard.iterdir())) == 300
        checked([*dense_cmd, '-c', 'gc.auto=299', 'gc', '--auto'])
        dense_index, = (dense_objects / 'pack').glob('*.idx')
        report = checked(['git', '-C', dense_repo, 'verify-pack', '-v', dense_index])
        assert {line.split()[0].decode() for line in report.splitlines() if b' blob ' in line} == dense_oids
        assert not any(dense_shard.iterdir())
        total += 3
        # Exercise both short and longer batches at the parallel verification
        # threshold. A damaged packed copy must prevent all loose-file removal.
        for duplicate_count, duplicate_size, fresh_count in (
            (16, 524288, 1008), (16, 524288, 1009), (128, 65536, 1),
        ):
            duplicate_repo = directory / f'gc-duplicates-{duplicate_count}-{fresh_count}'
            checked(['git', 'init', duplicate_repo])
            duplicate_store = duplicate_repo / '.git/objects'
            duplicate_loose = {}
            duplicate_rng = random.Random(371)
            for _ in range(duplicate_count):
                raw = f'blob {duplicate_size}\0'.encode() + duplicate_rng.randbytes(duplicate_size)
                key = hashlib.sha1(raw).hexdigest()
                path = duplicate_store / key[:2] / key[2:]
                path.parent.mkdir(exist_ok=True)
                duplicate_loose[path] = zlib.compress(raw, level=0)
                path.write_bytes(duplicate_loose[path])
            duplicate_gc = [binary, '-C', duplicate_repo, '-c', 'gc.auto=1', 'gc', '--auto']
            checked(duplicate_gc)
            duplicate_index, = (duplicate_store / 'pack').glob('*.idx')
            duplicate_pack = duplicate_index.with_suffix('.pack')
            duplicate_bytes = duplicate_pack.read_bytes()
            assert len(duplicate_bytes) > 8 * 1024 * 1024
            for path, payload in duplicate_loose.items():
                path.write_bytes(payload)
            duplicate_pack.write_bytes(duplicate_bytes[:12] + b'\0' + duplicate_bytes[13:])
            assert run(duplicate_gc).returncode == 128
            assert all(path.read_bytes() == payload for path, payload in duplicate_loose.items())
            duplicate_pack.write_bytes(duplicate_bytes)
            checked(duplicate_gc)
            assert all(not path.exists() for path in duplicate_loose)
            assert list((duplicate_store / 'pack').glob('*.idx')) == [duplicate_index]
            checked(['git', 'verify-pack', duplicate_index])
            total += 5
            # Test both a majority and a minority of duplicates. Only
            # the new blobs should appear in the additional pack.
            for path, payload in duplicate_loose.items():
                path.write_bytes(payload)
            fresh_blobs = {}
            for number in range(fresh_count):
                content = f'new alongside exact duplicates {number}'.encode()
                raw = f'blob {len(content)}\0'.encode() + content
                key = hashlib.sha1(raw).hexdigest()
                path = duplicate_store / key[:2] / key[2:]
                path.parent.mkdir(exist_ok=True)
                path.write_bytes(zlib.compress(raw))
                fresh_blobs[key] = content
            checked(duplicate_gc)
            extra_index, = set((duplicate_store / 'pack').glob('*.idx')) - {duplicate_index}
            extra_report = checked(['git', 'verify-pack', '-v', extra_index])
            assert {line.split()[0].decode() for line in extra_report.splitlines() if b' blob ' in line} == fresh_blobs.keys()
            assert all(not path.exists() for path in duplicate_loose)
            assert all(not (duplicate_store / oid[:2] / oid[2:]).exists() for oid in fresh_blobs)
            batch = checked(['git', '-C', duplicate_repo, 'cat-file', '--batch'],
                            input_bytes=''.join(f'{oid}\n' for oid in fresh_blobs).encode())
            assert batch == b''.join(f'{oid} blob {len(content)}\n'.encode() + content + b'\n'
                                     for oid, content in fresh_blobs.items())
            total += 4
        # Populate 128 directories evenly so any first eight qualify for four readers.
        scan_repo = directory / 'gc-scan'
        checked(['git', 'init', scan_repo])
        scan_objects = scan_repo / '.git/objects'
        buckets = [0] * 128
        scan_oids = set()
        for i in range(50000):
            canonical = b'blob 4\0' + i.to_bytes(4, 'little')
            digest = hashlib.sha1(canonical).hexdigest()
            bucket = int(digest[:2], 16)
            if bucket >= len(buckets) or buckets[bucket] == 64:
                continue
            shard = scan_objects / digest[:2]
            shard.mkdir(exist_ok=True)
            (shard / digest[2:]).write_bytes(zlib.compress(canonical))
            buckets[bucket] += 1
            scan_oids.add(digest)
            if len(scan_oids) == 8192:
                break
        assert len(scan_oids) == 8192
        checked([binary, '-C', scan_repo, '-c', 'gc.auto=8192', 'gc', '--auto'])
        assert not list((scan_objects / 'pack').glob('*.idx'))
        checked([binary, '-C', scan_repo, 'gc', '--auto'])
        scan_index, = (scan_objects / 'pack').glob('*.idx')
        report = checked(['git', '-C', scan_repo, 'verify-pack', '-v', scan_index])
        assert {line.split()[0].decode() for line in report.splitlines() if b' blob ' in line} == scan_oids
        assert all(not any((scan_objects / f'{i:02x}').iterdir()) for i in range(128))
        total += 3
        # Distinct pack indexes share hint slots. An incorrect hint must
        # fall back to ordinary lookup before a loose copy can be removed.
        many_repo = directory / 'gc-many-packs'
        checked(['git', 'init', many_repo])
        many_objects = many_repo / '.git/objects'
        many_paths = []
        hint_slots = {}
        collision = False
        for group in range(17):
            members = []
            for number in range(32):
                payload = f'pack {group} member {number}'.encode()
                if number == 0 and group < 2:
                    # These two blobs share both the slot and the hint tag.
                    payload = (b'collision 5151', b'collision 7253')[group]
                raw = f'blob {len(payload)}\0'.encode() + payload
                key = hashlib.sha1(raw).hexdigest()
                slot = key[2:8]
                if hint_slots.setdefault(slot, group) != group:
                    collision = True
                path = many_objects / key[:2] / key[2:]
                path.parent.mkdir(exist_ok=True)
                path.write_bytes(zlib.compress(raw))
                many_paths.append(path)
                members.append(key)
            checked(['git', '-C', many_repo, 'pack-objects', '--window=0', '.git/objects/pack/pack'],
                    input_bytes=('\n'.join(members) + '\n').encode())
        assert collision
        many_indexes = set((many_objects / 'pack').glob('*.idx'))
        assert len(many_indexes) == 17
        checked([binary, '-C', many_repo, '-c', 'gc.auto=1', 'gc', '--auto'])
        assert all(not path.exists() for path in many_paths)
        assert set((many_objects / 'pack').glob('*.idx')) == many_indexes
        for index_path in many_indexes:
            checked(['git', 'verify-pack', index_path])
        total += 3
        bulk_repo = directory / 'gc-bulk'
        checked(['git', 'init', bulk_repo])
        bulk_cmd = [binary, '-C', bulk_repo]
        bulk_objects = bulk_repo / '.git/objects'
        # Cross the default gc.auto threshold with a single primary pack.
        for i in range(6701):
            content = i.to_bytes(4, 'big') + bytes(320 * 1024 if i == 34 else 1020)
            loose_data = f'blob {len(content)}\0'.encode() + content
            oid = hashlib.sha1(loose_data).hexdigest()
            shard = bulk_objects / oid[:2]
            shard.mkdir(exist_ok=True)
            (shard / oid[2:]).write_bytes(zlib.compress(loose_data))
        bulk_loose = [entry for shard in bulk_objects.iterdir()
                      if shard.is_dir() and len(shard.name) == 2
                      for entry in shard.iterdir() if len(entry.name) == 38]
        bulk_payloads = {path: path.read_bytes() for path in bulk_loose}
        checked([*bulk_cmd, '-c', 'gc.auto=6701', 'gc', '--auto'])
        assert len(bulk_loose) == 6701 and all(path.exists() for path in bulk_loose)
        assert not list((bulk_objects / 'pack').glob('*.pack'))
        total += 2
        bad_bulk = bulk_loose[33]
        saved_bulk = bulk_payloads[bad_bulk]
        bad_bulk.write_bytes(b'invalid loose object')
        assert run([*bulk_cmd, '-c', 'gc.auto=1', 'gc', '--auto']).returncode == 128
        assert all(path.is_file() for path in bulk_loose)
        assert not list((bulk_objects / 'pack').glob('*.pack'))
        # Split a valid object into stored blocks and truncate only its trailer.
        raw_bulk = zlib.decompress(saved_bulk)
        encoder = zlib.compressobj(level=0)
        split_bulk = (encoder.compress(raw_bulk[:128]) + encoder.flush(zlib.Z_SYNC_FLUSH)
                      + encoder.compress(raw_bulk[128:]) + encoder.flush())
        assert zlib.decompress(split_bulk) == raw_bulk
        bad_bulk.write_bytes(split_bulk[:-4])
        assert run([*bulk_cmd, '-c', 'gc.auto=1', 'gc', '--auto']).returncode == 128
        assert all(path.is_file() for path in bulk_loose)
        assert not list((bulk_objects / 'pack').glob('*.pack'))
        total += 3
        bad_bulk.write_bytes(split_bulk)
        checked([*bulk_cmd, '-c', 'gc.auto=1', 'gc', '--auto'])
        bulk_index, = (bulk_objects / 'pack').glob('*.idx')
        checked(['git', '-C', bulk_repo, 'verify-pack', bulk_index])
        assert all(not path.exists() for path in bulk_loose)
        total += 6
        bulk_pack_dir = bulk_objects / 'pack'
        for path, payload in bulk_payloads.items():
            path.write_bytes(payload)
        bulk_pack = bulk_index.with_suffix('.pack')
        intact = bulk_pack.read_bytes()
        damaged = bytearray(intact)
        damaged[12] = 0  # Invalid object type in the first pack entry.
        bulk_pack.write_bytes(damaged)
        broken_result = run([*bulk_cmd, '-c', 'gc.auto=1', 'gc', '--auto'])
        assert broken_result.returncode == 128, broken_result
        assert all(path.read_bytes() == payload for path, payload in bulk_payloads.items())
        bulk_pack.write_bytes(intact)
        checked([*bulk_cmd, 'gc', '--auto'])
        assert all(not path.exists() for path in bulk_loose)
        assert list(bulk_pack_dir.glob('*.idx')) == [bulk_index]
        total += 4
        bulk_index.rename(directory / 'stashed-bulk.idx')
        bulk_index.with_suffix('.pack').rename(directory / 'stashed-bulk.pack')
        for index_path in previous_indexes:
            for original in (index_path, index_path.with_suffix('.pack')):
                (bulk_pack_dir / original.name).write_bytes(original.read_bytes())
        for path, payload in bulk_payloads.items():
            path.write_bytes(payload)
        duplicate = bulk_objects / one[:2] / one[2:]
        duplicate.parent.mkdir(exist_ok=True)
        duplicate.write_bytes(b'corrupt duplicate with a valid packed copy')
        old_bulk_indexes = set(bulk_pack_dir.glob('*.idx'))
        checked([*bulk_cmd, '-c', 'gc.auto=1', 'gc', '--auto'])
        new_bulk_index, = set(bulk_pack_dir.glob('*.idx')) - old_bulk_indexes
        new_bulk_report = checked(['git', '-C', bulk_repo, 'verify-pack', '-v', new_bulk_index])
        assert one.encode() not in new_bulk_report
        assert all(not path.exists() for path in [*bulk_loose, duplicate])
        total += 3
        for path, payload in bulk_payloads.items():
            path.write_bytes(payload)
        (bulk_repo / 'unique').write_bytes(b'new alongside packed duplicates')
        unique_oid = checked([*bulk_cmd, 'hash-object', '-w', 'unique']).strip().decode()
        before_mixed = set(bulk_pack_dir.glob('*.idx'))
        checked([*bulk_cmd, 'gc', '--auto'])
        mixed_index, = set(bulk_pack_dir.glob('*.idx')) - before_mixed
        mixed_report = checked(['git', '-C', bulk_repo, 'verify-pack', '-v', mixed_index])
        assert [line.split()[0] for line in mixed_report.splitlines() if b' blob ' in line] == [unique_oid.encode()]
        assert all(not path.exists() for path in bulk_loose)
        assert not (bulk_objects / unique_oid[:2] / unique_oid[2:]).exists()
        total += 3
        def compare(*argv, returncode=0, sorted_lines=False):
            nonlocal total
            expected = run(['git', '-C', repo, *argv])
            actual = run([binary, '-C', repo, *argv])
            left, right = expected.stdout, actual.stdout
            if sorted_lines:
                left, right = sorted(left.splitlines()), sorted(right.splitlines())
            assert expected.returncode == actual.returncode == returncode, (argv, expected.returncode, actual.returncode, actual.stderr)
            assert left == right, (argv, expected.stdout, actual.stdout, actual.stderr)
            total += 1
        compare('rev-parse', 'HEAD')
        compare('rev-parse', '--abbrev-ref', 'HEAD')
        compare('rev-parse', 'origin/main')
        compare('rev-parse', '--show-toplevel')
        compare('rev-parse', '--git-dir')
        compare('rev-parse', '--git-common-dir')
        compare('rev-parse', '--is-inside-work-tree')
        compare('rev-parse', '--short', 'HEAD')
        compare('rev-parse', '--short=10', 'HEAD')
        compare('rev-parse', '--verify', 'HEAD')
        compare('rev-parse', '--verify', '--quiet', '--end-of-options', 'refs/heads/main')
        compare('rev-parse', '--verify', '--quiet', '--end-of-options', 'refs/heads/nonexistent', returncode=1)
        compare('symbolic-ref', 'HEAD')
        compare('symbolic-ref', '-q', 'HEAD')
        compare('check-ref-format', '--branch', 'feature/x')
        compare('check-ref-format', '--branch', '-bad', returncode=128)
        compare('check-ref-format', '--branch', 'a..b', returncode=128)
        compare('branch', '--list', '--no-color')
        compare('branch', '--no-color')
        compare('branch', '-a', '--no-color')
        compare('branch', '-r', '--no-color')
        compare('show-ref')
        compare('show-ref', '--heads')
        compare('show-ref', '--tags')
        compare('tag')
        compare('tag', '-l')
        compare('ls-files')
        compare('ls-files', '--', 'src')
        compare('ls-tree', 'HEAD')
        compare('ls-tree', '-r', 'HEAD')
        compare('ls-tree', '--name-only', 'HEAD')
        compare('ls-tree', '-r', '--name-only', 'HEAD')
        compare('hash-object', 'tracked')
        compare('rev-list', '--tags', '--max-count=1')
        compare('remote')
        compare('remote', '-v')
        compare('remote', '--verbose')
        compare('remote', 'get-url', 'origin')
        compare('config', '--get', 'remote.origin.url')
        compare('config', '--get', 'missing.key', returncode=1)
        compare('status', '--porcelain', '-b')
        compare('cat-file', '-e', initial[:8].decode() + '^{commit}')
        compare('cat-file', '-e', 'v1.1.0^{commit}')
        compare('rev-list', 'HEAD', '--count')
        compare('rev-list', 'other..HEAD', '--count')
        compare('rev-list', '--left-right', '--count', 'other...HEAD')
        compare('rev-list', '--count', '--left-right', 'HEAD...other')
        compare('merge-base', '--is-ancestor', 'other', 'HEAD')
        compare('merge-base', '--is-ancestor', 'HEAD', 'other', returncode=1)
        compare('merge-base', 'other', 'HEAD')
        compare('cat-file', '-e', 'HEAD^{commit}')
        compare('describe', '--tags', '--always', '--long', '--dirty', '--abbrev=8')
        compare('describe', '--tags', 'other', '--always')
        compare('log', 'other..HEAD', f'--format={LOG_FORMAT}', '--max-count=100')
        compare('for-each-ref', '--count=100', '--sort=-creatordate', '--contains=other', '--merged=HEAD', f'--format={REF_FORMAT}', 'refs/tags')
        compare('for-each-ref', '--count=100', '--sort=-creatordate', '--contains=HEAD~5', '--merged=HEAD', f'--format={REF_FORMAT}', 'refs/tags')
        compare('status', '--porcelain')
        (repo / 'tracked').write_text('dirty\n')
        compare('status', '--porcelain')
        compare('describe', '--tags', '--always', '--long', '--dirty')
        (repo / 'extra.zig').write_text('untracked\n')
        (repo / 'ignored').mkdir()
        (repo / 'ignored/file').write_text('preserve\n')
        (repo / 'new-dir').mkdir()
        (repo / 'new-dir/file.zig').write_text('new\n')
        (repo / 'space name').write_text('quoted\n')
        (repo / 'line\nname').write_text('quoted\n')
        (repo / 'café.zig').write_text('quoted\n')
        compare('status', '--porcelain', sorted_lines=True)
        compare('status', '--porcelain', '--ignored')
        compare('--no-pager', '-c', 'core.quotePath=false', 'status', '--short', '--branch', sorted_lines=True)
        compare('--no-pager', '-c', 'core.quotePath=false', 'status', '--short', '--branch', '--', sorted_lines=True)
        compare('--no-pager', '-c', 'core.quotePath=false', 'status', '--short', '--branch', '--', 'src')
        compare('ls-files', '--others', '--exclude-standard')
        compare('ls-files', '--others', '--exclude-standard', '-z')
        compare('ls-files', '--others', '--exclude-standard', '--', 'new-dir')
        compare('cat-file', '-t', 'HEAD')
        compare('cat-file', '-t', 'v1.1.0')
        head_tree = git('rev-parse', 'HEAD^{tree}').strip().decode()
        head_blob = git('rev-parse', 'HEAD:tracked').strip().decode()
        compare('cat-file', '-t', head_tree)
        compare('cat-file', '-t', head_blob)
        compare('cat-file', '-s', 'HEAD')
        compare('cat-file', '-s', head_blob)
        compare('cat-file', '-p', 'HEAD')
        compare('cat-file', '-p', head_tree)
        compare('cat-file', '-p', head_blob)
        compare('cat-file', '-p', 'v1.1.0')
        compare('show', 'HEAD:tracked')
        compare('show', 'HEAD~1:src/code.zig')
        compare('--no-pager', '-c', 'core.quotePath=false', 'log', '--oneline', '--no-color', '-n', '5')
        compare('--no-pager', '-c', 'core.quotePath=false', 'log', '--oneline', '--no-color', '-n', '5', '--')
        compare('--no-pager', '-c', 'core.quotePath=false', 'log', '--oneline', '--no-color', '-n', '5', 'HEAD~2', '--', 'tracked')
        compare('--no-pager', '-c', 'core.quotePath=false', 'log', '--oneline', '--stat', '--no-color', '-n', '3')
        compare('--no-pager', '-c', 'core.quotePath=false', 'log', '--oneline', '--name-only', '--no-color', '-n', '3')
        compare('--no-pager', '-c', 'core.quotePath=false', 'log', '--oneline', '--name-status', '--no-color', '-n', '3')
        compare('--no-pager', '-c', 'core.quotePath=false', 'diff', '--no-color')
        compare('--no-pager', '-c', 'core.quotePath=false', 'diff', '--no-color', 'HEAD~1..HEAD')
        compare('diff', '--name-only', 'HEAD~1..HEAD')
        compare('diff', '--name-only', '-z', 'HEAD~1..HEAD')
        compare('diff', '--name-status', 'HEAD~1..HEAD')
        compare('diff', '--stat', 'HEAD~1..HEAD')
        compare('diff', '--shortstat', 'HEAD~1..HEAD')
        compare('diff', '--quiet', returncode=1)
        compare('diff', '--cached', '--quiet', returncode=0)
        compare('--no-pager', '-c', 'core.quotePath=false', 'show', '--no-color', '--stat', '--patch', '--pretty=tformat:%h %ad %s', '--date=iso-strict', initial.decode(), '--')
        compare('--no-pager', '-c', 'core.quotePath=false', 'blame', '-L', '1,5', 'HEAD', '--', 'tracked')
        compare('--no-pager', '-c', 'core.quotePath=false', 'blame', '-L', '1,1', '--', 'src/code.zig')
        checked([binary, '-C', repo, 'checkout', '-q', '--', '.'])
        assert (repo / 'tracked').read_text() != 'dirty\n'
        checked([binary, '-C', repo, 'clean', '-fd'])
        assert not (repo / 'extra.zig').exists()
        assert (repo / 'ignored/file').exists()
        # Separate microagent fixture for multi-hunk/no-newline diff, credential pathspec exclusions, show, and blame
        ma_repo = directory / 'microagent-fixture'
        checked(['git', 'init', '-b', 'main', ma_repo])
        def ma_git(*argv):
            return checked(['git', '-C', ma_repo, *argv])
        ma_git('config', 'user.name', 'Fixture')
        ma_git('config', 'user.email', 'fixture@example.invalid')
        (ma_repo / 'src').mkdir()
        (ma_repo / 'src/code.zig').write_text('const a = 1;\nconst b = 2;\nconst c = 3;\nconst d = 4;\nconst e = 5;\nconst f = 6;\n')
        (ma_repo / 'note.txt').write_text('no trailing newline')
        ma_git('add', '.')
        ma_git('commit', '-m', 'root commit')
        ma_root = ma_git('rev-parse', 'HEAD').strip().decode()
        (ma_repo / '.env').write_text('SECRET=topsecret\n')
        (ma_repo / 'secret.pem').write_text('-----BEGIN PRIVATE KEY-----\n')
        (ma_repo / 'src/code.zig').write_text('const a = 10;\nconst b = 2;\nconst c = 3;\nconst d = 4;\nconst e = 5;\nconst f = 60;\n')
        (ma_repo / 'note.txt').write_text('updated no newline')
        ma_git('add', '.')
        ma_git('commit', '-m', 'update code and secrets')
        (ma_repo / 'src/code.zig').write_text('const a = 10;\nconst b = 22;\nconst c = 3;\nconst d = 4;\nconst e = 55;\nconst f = 60;\n')
        (ma_repo / 'note.txt').write_text('working no newline')
        def compare_ma(*argv, returncode=0):
            nonlocal total
            expected = run(['git', '-C', ma_repo, *argv])
            actual = run([binary, '-C', ma_repo, *argv])
            assert expected.returncode == actual.returncode == returncode, (argv, expected.returncode, actual.returncode, actual.stderr)
            assert expected.stdout == actual.stdout, (argv, expected.stdout, actual.stdout, actual.stderr)
            total += 1
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'diff', '--no-color')
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'diff', '--stat')
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'diff', '--name-only')
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'diff', '--name-status')
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'diff', '--no-color', 'HEAD~1..HEAD')
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'diff', '--name-only', 'HEAD~1..HEAD')
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'diff', '--name-status', 'HEAD~1..HEAD')
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'diff', '--no-color', 'HEAD~1', '--', ':(exclude,icase).env', ':(exclude,icase)**/.env', ':(exclude,icase)*.pem')
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'show', '--no-color', '--stat', '--patch', '--pretty=tformat:%h %ad %s', '--date=iso-strict', 'HEAD', '--', ':(exclude,icase).env', ':(exclude,icase)*.pem')
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'show', '--no-color', '--stat', '--patch', '--pretty=tformat:%h %ad %s', '--date=iso-strict', ma_root, '--')
        compare_ma('show', 'HEAD:src/code.zig')
        compare_ma('show', 'HEAD~1:src/code.zig')
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'blame', '-L', '1,5', 'HEAD', '--', 'src/code.zig')
        (ma_repo / 'staged.txt').write_text('staged line 1\nstaged line 2\n')
        ma_git('add', 'staged.txt', 'src/code.zig')
        compare_ma('diff', '--cached', '--no-color')
        compare_ma('diff', '--staged', '--stat')
        compare_ma('diff', '--cached', '--shortstat')
        compare_ma('diff', '--cached', '--quiet', returncode=1)
        compare_ma('diff', '--cached', '--name-only')
        compare_ma('diff', '--cached', '--name-only', '-z')
        compare_ma('diff', '--cached', '--name-status')
        ma_git('reset', '--hard', 'HEAD')
        compare_ma('diff', '--quiet', returncode=0)
        compare_ma('--no-pager', '-c', 'core.quotePath=false', 'blame', '-L', '1,5', '--', 'src/code.zig')
        ma_head = ma_git('rev-parse', 'HEAD')
        checked([binary, '-C', ma_repo, 'checkout', '-q', '-b', 'feature-test'])
        assert checked([binary, '-C', ma_repo, 'rev-parse', '--abbrev-ref', 'HEAD']) == b'feature-test\n'
        assert checked([binary, '-C', ma_repo, 'rev-parse', 'HEAD']) == ma_head
        assert run([binary, '-C', ma_repo, 'checkout', '-q', '-b', 'feature-test']).returncode != 0
        checked([binary, '-C', ma_repo, 'checkout', '-q', '-b', 'feature-root', 'HEAD~1'])
        assert checked([binary, '-C', ma_repo, 'rev-parse', '--abbrev-ref', 'HEAD']) == b'feature-root\n'
        assert checked([binary, '-C', ma_repo, 'rev-parse', 'HEAD']).strip().decode() == ma_root
        # Forked branch for triple-dot diff, merge-base, rev-list --left-right --count, switch, branch -d/-D/-m, tag, merge --ff-only, hash-object -w, update-ref
        (ma_repo / 'fork.txt').write_text('fork branch file\n')
        ma_git('add', 'fork.txt')
        ma_git('commit', '-m', 'fork commit')
        compare_ma('merge-base', 'main', 'feature-root')
        compare_ma('rev-list', '--left-right', '--count', 'main...feature-root')
        compare_ma('diff', '--no-color', 'main...feature-root')
        compare_ma('diff', '--stat', 'main...feature-root')
        checked([binary, '-C', ma_repo, 'switch', 'main'])
        assert checked([binary, '-C', ma_repo, 'symbolic-ref', 'HEAD']) == b'refs/heads/main\n'
        # Diverged merge --ff-only must fail
        assert run([binary, '-C', ma_repo, 'merge', '--ff-only', 'feature-root']).returncode != 0
        # Unmerged branch -d must fail, -D must succeed
        assert run([binary, '-C', ma_repo, 'branch', '-d', 'feature-root']).returncode != 0
        checked([binary, '-C', ma_repo, 'branch', '-D', 'feature-root'])
        assert run([binary, '-C', ma_repo, 'rev-parse', '--verify', '--quiet', 'refs/heads/feature-root']).returncode == 1
        # switch -c, branch -m, branch -d (merged), merge --ff-only (fast-forward)
        checked([binary, '-C', ma_repo, 'switch', '-c', 'ff-branch', 'HEAD~1'])
        assert checked([binary, '-C', ma_repo, 'rev-parse', 'HEAD']).strip().decode() == ma_root
        checked([binary, '-C', ma_repo, 'merge', '--ff-only', 'main'])
        assert checked([binary, '-C', ma_repo, 'rev-parse', 'HEAD']) == ma_head
        checked([binary, '-C', ma_repo, 'branch', '-m', 'ff-renamed'])
        assert checked([binary, '-C', ma_repo, 'rev-parse', '--abbrev-ref', 'HEAD']) == b'ff-renamed\n'
        checked([binary, '-C', ma_repo, 'branch', '-m', 'feature-test', 'feature-renamed'])
        checked([binary, '-C', ma_repo, 'switch', 'main'])
        checked([binary, '-C', ma_repo, 'branch', '-d', 'ff-renamed'])
        checked([binary, '-C', ma_repo, 'branch', '-d', 'feature-renamed'])
        # Tags: lightweight, annotated, delete
        checked([binary, '-C', ma_repo, 'tag', 'lw-tag', 'HEAD~1'])
        assert checked(['git', '-C', ma_repo, 'rev-parse', 'lw-tag']).strip().decode() == ma_root
        checked([binary, '-C', ma_repo, 'tag', '-a', 'ann-tag', '-m', 'annotated release'])
        assert checked(['git', '-C', ma_repo, 'cat-file', '-t', 'ann-tag']) == b'tag\n'
        checked(['git', '-C', ma_repo, 'fsck', '--full'])
        checked([binary, '-C', ma_repo, 'tag', '-d', 'lw-tag'])
        checked([binary, '-C', ma_repo, 'tag', '-d', 'ann-tag'])
        # hash-object -w
        (ma_repo / 'blob-test.txt').write_text('hash object write test\n')
        written_oid = checked([binary, '-C', ma_repo, 'hash-object', '-w', 'blob-test.txt']).strip().decode()
        assert checked(['git', '-C', ma_repo, 'cat-file', '-p', written_oid]) == b'hash object write test\n'
        # update-ref: create, CAS update, CAS mismatch, delete
        zero_oid = '0' * 40
        checked([binary, '-C', ma_repo, 'update-ref', 'refs/heads/ur-test', ma_root, zero_oid])
        assert checked(['git', '-C', ma_repo, 'rev-parse', 'refs/heads/ur-test']).strip().decode() == ma_root
        assert run([binary, '-C', ma_repo, 'update-ref', 'refs/heads/ur-test', ma_head.strip().decode(), zero_oid]).returncode != 0
        checked([binary, '-C', ma_repo, 'update-ref', 'refs/heads/ur-test', ma_head.strip().decode(), ma_root])
        assert checked(['git', '-C', ma_repo, 'rev-parse', 'refs/heads/ur-test']) == ma_head
        checked([binary, '-C', ma_repo, 'update-ref', '-d', 'refs/heads/ur-test', ma_head.strip().decode()])
        assert run([binary, '-C', ma_repo, 'rev-parse', '--verify', '--quiet', 'refs/heads/ur-test']).returncode == 1
        # Detached HEAD symbolic-ref -q returns 1
        checked([binary, '-C', ma_repo, 'checkout', ma_root])
        compare_ma('symbolic-ref', '-q', 'HEAD', returncode=1)
        compare_ma('symbolic-ref', 'HEAD', returncode=128)
        checked([binary, '-C', ma_repo, 'switch', 'main'])
        total += 32
        checked([binary, '-C', repo, 'reset', '--hard', initial.decode()])
        compare('status', '--porcelain')
        compare('rev-parse', 'HEAD')
        checked([binary, '-C', repo, 'checkout', 'other'])
        compare('rev-parse', '--abbrev-ref', 'HEAD')
        checked([binary, '-C', repo, 'fsck', '--full'])
        total += 4
        total += check_edits_stay_visible(binary, directory)
        total += check_submodule_preserved(binary, directory)
        history, revisions = make_history(directory)
        shallow = directory / 'shallow'
        checked(['git', 'clone', '--depth', '2', '--branch', 'main', history.as_uri(), shallow])
        total += check_shallow(binary, shallow)
        total += check_sparse(binary, history, revisions, directory / 'sparse', cone=False)
        total += check_sparse(binary, history, revisions, directory / 'sparse-cone', cone=True)
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.backend()
            def do_POST(self):
                self.backend()
            def log_message(self, format, *args):
                pass
            def backend(self):
                path, _, query = self.path.partition('?')
                env = dict(os.environ, GIT_PROJECT_ROOT=str(directory), GIT_HTTP_EXPORT_ALL='1',
                           PATH_INFO=path, QUERY_STRING=query, REQUEST_METHOD=self.command,
                           CONTENT_TYPE=self.headers.get('Content-Type', ''),
                           CONTENT_LENGTH=self.headers.get('Content-Length', '0'))
                body = self.rfile.read(int(env['CONTENT_LENGTH']))
                result = subprocess.run(['git', 'http-backend'], input=body, env=env, capture_output=True)
                head, payload = result.stdout.split(b'\r\n\r\n', 1)
                headers = [line.split(b':', 1) for line in head.split(b'\r\n')]
                status = next((int(value.strip().split()[0]) for key, value in headers if key.lower() == b'status'), 200)
                self.send_response(status)
                for key, value in headers:
                    if key.lower() != b'status':
                        self.send_header(key.decode(), value.strip().decode())
                self.end_headers()
                self.wfile.write(payload)
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            checked(['git', '--git-dir', directory / 'remote.git', 'config', 'uploadpack.allowFilter', 'true'])
            checked(['git', '--git-dir', directory / 'remote.git', 'config', 'uploadpack.allowAnySHA1InWant', 'true'])
            url = f'http://127.0.0.1:{server.server_port}/remote.git'
            destination = directory / 'clone'
            checked([binary, 'clone', '--branch', 'main', '--filter=blob:none', url, destination])
            assert checked(['git', '-C', destination, 'rev-parse', 'HEAD']) == checked(['git', '--git-dir', directory / 'remote.git', 'rev-parse', 'main'])
            checked(['git', '-C', destination, 'fsck', '--full'])
            assert (destination / 'tracked').exists()
            checked([binary, '-C', destination, 'fetch', 'origin', '--prune', '--progress'])
            checked([binary, '-C', destination, 'pull', '--progress'])
            checked([binary, '-C', destination, 'checkout', 'origin/main'])
            assert checked([binary, '-C', destination, 'branch', '--list', '--no-color']) == checked(['git', '-C', destination, 'branch', '--list', '--no-color'])
            checked([binary, '-C', destination, 'checkout', 'main'])
            tracked_status = run([binary, '-C', destination, 'status', '--porcelain', '-b'])
            assert tracked_status.stdout == checked(['git', '-C', destination, 'status', '--porcelain', '-b'])
            git('reset', '--hard', 'origin/main')
            (repo / 'tracked').write_text('network update\n')
            (repo / 'src/code.zig').chmod(0o755)
            (repo / 'link').symlink_to('tracked')
            git('add', '.')
            git('commit', '-m', 'network update')
            git('push', '--force', 'origin', 'HEAD:main')
            checked([binary, '-C', destination, 'fetch', '--all', '-p'])
            checked([binary, '-C', destination, 'pull', '--progress'])
            assert (destination / 'tracked').read_text() == 'network update\n'
            assert (destination / 'link').is_symlink()
            assert (destination / 'src/code.zig').stat().st_mode & 0o111
            assert checked(['git', '-C', destination, 'status', '--porcelain']) == b''
            checked(['git', '-C', destination, 'pack-refs', '--all'])
            checked(['git', '--git-dir', directory / 'remote.git', 'update-ref', '-d', 'refs/heads/other'])
            background_fetch = (
                '-c', 'maintenance.auto=false', '-c', 'gc.auto=0', '-c', 'fetch.writeCommitGraph=false',
                '-c', 'credential.interactive=false', '-c', 'core.askPass=',
                'fetch', '--dry-run', '--porcelain', '--prune', '--no-recurse-submodules', 'origin',
            )
            fetch_head = destination / '.git/FETCH_HEAD'
            saved_fetch_head = fetch_head.read_bytes() if fetch_head.exists() else None
            assert checked([binary, '-C', destination, *background_fetch]) == checked(
                ['git', '-C', destination, *background_fetch]
            )
            assert (fetch_head.read_bytes() if fetch_head.exists() else None) == saved_fetch_head
            assert checked(['git', '-C', destination, 'show-ref', '--verify', 'refs/remotes/origin/other'])
            total += 1
            checked([binary, '-C', destination, 'fetch', 'origin', '--prune'])
            assert run(['git', '-C', destination, 'show-ref', '--verify', 'refs/remotes/origin/other']).returncode != 0
            checked([binary, '-C', destination, 'remote', 'set-url', 'origin', url])
            assert checked([binary, '-C', destination, 'remote', 'get-url', 'origin']).strip() == url.encode()
            (destination / 'untracked.zig').write_text('delete me\n')
            (destination / 'nested').mkdir()
            checked(['git', 'init', destination / 'nested'])
            checked([binary, '-C', destination, 'clean', '-fd'])
            assert not (destination / 'untracked.zig').exists()
            assert (destination / 'nested/.git').is_dir()
            # The new commit returns to file contents from before the shallow boundary.
            history_url = f'http://127.0.0.1:{server.server_port}/history.git'
            checked(['git', '-C', shallow, 'remote', 'set-url', 'origin', history_url])
            (history / 'src/main.txt').write_text('version 0\n')
            checked(['git', '-C', history, 'commit', '-am', 'back to version 0'])
            checked(['git', '-C', history, 'push', directory / 'history.git', 'main'])
            checked([binary, '-C', shallow, 'fetch', 'origin', '--prune'])
            compare_at(binary, shallow, 'rev-list', '--left-right', '--count', 'HEAD...origin/main')
            checked([binary, '-C', shallow, 'pull', '--progress'])
            assert (shallow / 'src/main.txt').read_text() == 'version 0\n'
            checked(['git', '-C', shallow, 'fsck', '--full'])
            total += check_shallow(binary, shallow) + 2
            original_config = (destination / '.git/config').read_bytes()
            original_head = checked(['git', '-C', destination, 'rev-parse', 'HEAD'])
            head_path = destination / '.git/HEAD'
            head_bytes = head_path.read_bytes()
            head_path.write_text('invalid-head\n')
            assert run([binary, '-C', destination, 'fsck', '--full']).returncode != 0
            head_path.write_bytes(head_bytes)
            tracked_before = (destination / 'tracked').read_bytes()
            blob = checked(['git', '-C', destination, 'hash-object', '-w', 'tracked']).strip()
            tree_bytes = b'100644 .git\0' + bytes.fromhex(blob.decode())
            bad_tree = subprocess.run(['git', '-C', str(destination), 'hash-object', '--literally', '-w', '-t', 'tree', '--stdin'], input=tree_bytes, capture_output=True, check=True).stdout.strip()
            bad_commit = checked(['git', '-C', destination, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit-tree', bad_tree.decode(), '-m', 'unsafe tree']).strip()
            rejected = run([binary, '-C', destination, 'reset', '--hard', bad_commit.decode()])
            assert rejected.returncode != 0
            assert (destination / '.git/config').read_bytes() == original_config
            assert (destination / 'tracked').read_bytes() == tracked_before
            assert checked(['git', '-C', destination, 'rev-parse', 'HEAD']) == original_head
            assert not (destination / '.git/index.lock').exists()
            assert run([binary, '-C', destination, 'fsck', '--full']).returncode != 0
            # Phase 4: ls-remote & smart-HTTP push
            checked(['git', '--git-dir', directory / 'remote.git', 'config', 'http.receivepack', 'true'])
            expected_ls = checked(['git', '-C', destination, 'ls-remote', '--heads', 'origin'])
            actual_ls = checked([binary, '-C', destination, 'ls-remote', '--heads', 'origin'])
            assert expected_ls == actual_ls, (expected_ls, actual_ls)
            assert checked([binary, '-C', destination, 'ls-remote', '--heads', url]) == expected_ls
            # Create a local commit with ugit and push via --dry-run then real push
            (destination / 'pushed.txt').write_text('pushed from ugit\n')
            checked([binary, '-C', destination, 'add', '-A'])
            checked([binary, '-C', destination, 'commit', '-m', 'push test commit'])
            local_pushed = checked(['git', '-C', destination, 'rev-parse', 'HEAD'])
            remote_before = checked(['git', '--git-dir', directory / 'remote.git', 'rev-parse', 'main'])
            assert local_pushed != remote_before
            checked([binary, '-C', destination, 'push', '--dry-run', 'origin', 'main'])
            assert checked(['git', '--git-dir', directory / 'remote.git', 'rev-parse', 'main']) == remote_before
            checked([binary, '-C', destination, 'push', 'origin', 'main'])
            assert checked(['git', '--git-dir', directory / 'remote.git', 'rev-parse', 'main']) == local_pushed
            checked(['git', '--git-dir', directory / 'remote.git', 'fsck', '--full'])
            total += 6

            # Phase 1, 2, 3, 5 conformance in dedicated fixture
            p_repo = directory / 'phases-fixture'
            checked(['git', 'init', '-b', 'main', p_repo])
            def p_git(*argv):
                return checked(['git', '-C', p_repo, *argv])
            p_git('config', 'user.name', 'Fixture')
            p_git('config', 'user.email', 'fixture@example.invalid')
            (p_repo / 'base.txt').write_text('line 1\nline 2\nline 3\n')
            checked([binary, '-C', p_repo, 'add', '-A'])
            tree1 = checked([binary, '-C', p_repo, 'write-tree']).strip().decode()
            assert tree1 == p_git('write-tree').strip().decode()
            checked([binary, '-C', p_repo, 'commit', '-m', 'initial phase commit'])
            c1 = p_git('rev-parse', 'HEAD').strip().decode()
            checked(['git', '-C', p_repo, 'fsck', '--full'])

            # Phase 1: add, restore --staged, commit -F -, commit --amend, read-tree -u --reset
            (p_repo / 'temp.txt').write_text('staged then unstaged\n')
            checked([binary, '-C', p_repo, 'add', '--', 'temp.txt'])
            assert checked([binary, '-C', p_repo, 'diff', '--cached', '--name-only']) == b'temp.txt\n'
            checked([binary, '-C', p_repo, 'restore', '--staged', '--', 'temp.txt'])
            assert checked([binary, '-C', p_repo, 'diff', '--cached', '--name-only']) == b''
            (p_repo / 'temp.txt').unlink()

            (p_repo / 'base.txt').write_text('line 1\nline 2 modified\nline 3\n')
            checked([binary, '-C', p_repo, 'add', '-A'])
            checked([binary, '-C', p_repo, 'commit', '--no-verify', '-q', '-F', '-'], input_bytes=b'second commit\n\nwith body\n')
            c2 = p_git('rev-parse', 'HEAD').strip().decode()
            assert c2 != c1
            checked([binary, '-C', p_repo, 'commit', '--amend', '-m', 'second commit amended\n\nwith body'])
            c2_amended = p_git('rev-parse', 'HEAD').strip().decode()
            assert c2_amended != c2
            assert p_git('rev-parse', 'HEAD~1').strip().decode() == c1
            checked([binary, '-C', p_repo, 'read-tree', '-u', '--reset', tree1])
            assert (p_repo / 'base.txt').read_text() == 'line 1\nline 2\nline 3\n'
            checked([binary, '-C', p_repo, 'reset', '--hard', 'HEAD', '--'])
            assert (p_repo / 'base.txt').read_text() == 'line 1\nline 2 modified\nline 3\n'
            total += 9

            # Phase 5: byte-for-byte oracle comparisons
            def compare_p(*argv, returncode=0, input_bytes=None):
                nonlocal total
                expected = run(['git', '-C', p_repo, *argv], input_bytes=input_bytes)
                actual = run([binary, '-C', p_repo, *argv], input_bytes=input_bytes)
                assert expected.returncode == actual.returncode == returncode, (argv, expected.returncode, actual.returncode, actual.stderr)
                assert expected.stdout == actual.stdout, (argv, expected.stdout, actual.stdout, actual.stderr)
                total += 1
            batch_in = f'HEAD\n{tree1}\nHEAD:base.txt\nnonexistent-ref\n'.encode()
            compare_p('cat-file', '--batch-check=%(objecttype)', input_bytes=batch_in)
            compare_p('log', '-1', '--format=%s', '--end-of-options', 'HEAD', '--')
            compare_p('log', '-1', '--format=%B', 'HEAD')
            compare_p('log', '--since=1700000000', '--format=%s', 'HEAD')
            compare_p('log', '--since=1999999999', '--format=%s', 'HEAD')
            compare_p('for-each-ref', '--format=%(refname)%09%(objectname)', 'refs/heads')
            compare_p('for-each-ref', '--format=%(refname)%09%(objectname)')
            compare_p('branch', '--list', '--format=%(refname:short)', '--', 'main')
            compare_p('diff', '--name-only', '--no-renames', '-z', '--end-of-options', 'HEAD~1', 'HEAD', '--')

            # Phase 2: worktree add --detach, list --porcelain, remove --force, prune
            wt_dir = directory / 'phase2-wt'
            checked([binary, '-C', p_repo, 'worktree', 'add', '--quiet', '--detach', str(wt_dir), 'HEAD'])
            assert (wt_dir / 'base.txt').read_text() == 'line 1\nline 2 modified\nline 3\n'
            compare_p('worktree', 'list', '--porcelain')
            checked([binary, '-C', p_repo, 'worktree', 'remove', '--force', str(wt_dir)])
            assert not wt_dir.exists()
            compare_p('worktree', 'list', '--porcelain')
            checked([binary, '-C', p_repo, 'worktree', 'prune'])
            total += 3

            # Phase 3: merge --no-ff, merge --squash, conflicting merge + diff --diff-filter=U + merge --abort, cherry-pick
            checked([binary, '-C', p_repo, 'switch', '-c', 'side-clean', c1])
            (p_repo / 'side.txt').write_text('from side branch\n')
            checked([binary, '-C', p_repo, 'add', '-A'])
            checked([binary, '-C', p_repo, 'commit', '-m', 'side clean commit'])
            side_commit = p_git('rev-parse', 'HEAD').strip().decode()
            checked([binary, '-C', p_repo, 'switch', 'main'])
            checked([binary, '-C', p_repo, 'merge', '--no-ff', '-m', 'merge side-clean', 'side-clean'])
            assert (p_repo / 'side.txt').read_text() == 'from side branch\n'
            assert p_git('rev-parse', 'HEAD^2').strip().decode() == side_commit

            checked([binary, '-C', p_repo, 'switch', '-c', 'side-squash', c1])
            (p_repo / 'squash.txt').write_text('squashed content\n')
            checked([binary, '-C', p_repo, 'add', '-A'])
            checked([binary, '-C', p_repo, 'commit', '-m', 'squash commit'])
            checked([binary, '-C', p_repo, 'switch', 'main'])
            checked([binary, '-C', p_repo, 'merge', '--squash', 'side-squash'])
            assert (p_repo / 'squash.txt').read_text() == 'squashed content\n'
            checked([binary, '-C', p_repo, 'commit', '-m', 'apply squash'])

            checked([binary, '-C', p_repo, 'switch', '-c', 'side-conflict', c1])
            (p_repo / 'base.txt').write_text('line 1\nline 2 conflict\nline 3\n')
            checked([binary, '-C', p_repo, 'add', '-A'])
            checked([binary, '-C', p_repo, 'commit', '-m', 'conflict commit'])
            checked([binary, '-C', p_repo, 'switch', 'main'])
            conflict_res = run([binary, '-C', p_repo, 'merge', 'side-conflict'])
            assert conflict_res.returncode == 1, conflict_res
            compare_p('diff', '--name-only', '-z', '--diff-filter=U')
            checked([binary, '-C', p_repo, 'merge', '--abort'])
            assert (p_repo / 'base.txt').read_text() == 'line 1\nline 2 modified\nline 3\n'
            assert checked([binary, '-C', p_repo, 'diff', '--name-only', '-z', '--diff-filter=U']) == b''

            checked([binary, '-C', p_repo, 'switch', '-c', 'side-cp', c1])
            (p_repo / 'picked.txt').write_text('cherry picked\n')
            checked([binary, '-C', p_repo, 'add', '-A'])
            checked([binary, '-C', p_repo, 'commit', '-m', 'cherry-pick source'])
            cp_commit = p_git('rev-parse', 'HEAD').strip().decode()
            checked([binary, '-C', p_repo, 'switch', 'main'])
            checked([binary, '-C', p_repo, 'cherry-pick', cp_commit])
            assert (p_repo / 'picked.txt').read_text() == 'cherry picked\n'
            checked([binary, '-C', p_repo, 'branch', '-D', '--', 'side-clean', 'side-squash', 'side-conflict', 'side-cp'])
            checked(['git', '-C', p_repo, 'fsck', '--full'])
            total += 10

            # Paseo upstream (getpaseo/paseo eafd3847) byte-for-byte conformance suite.
            paseo_repo = Path(scratch) / 'paseo-repo'
            paseo_repo.mkdir()
            checked([binary, '-C', paseo_repo, 'init', '-q'])
            assert (paseo_repo / '.git' / 'HEAD').exists()
            checked(['git', '-C', paseo_repo, 'config', 'user.name', 'Test User'])
            checked(['git', '-C', paseo_repo, 'config', 'user.email', 'test@example.invalid'])
            # Unborn status --porcelain=v2
            assert checked([binary, '-C', paseo_repo, 'status', '--porcelain=v2', '--branch']) == checked(
                ['git', '-C', paseo_repo, 'status', '--porcelain=v2', '--branch']
            )
            (paseo_repo / '.gitignore').write_text('*.log\nignored_dir/\n')
            (paseo_repo / '.gitattributes').write_text('*.txt text eol=lf\n*.bin -text\n')
            (paseo_repo / 'hello.txt').write_text('hello\nworld\n')
            (paseo_repo / 'sub').mkdir()
            (paseo_repo / 'sub' / 'nested.txt').write_text('nested\n')
            checked(['git', '-C', paseo_repo, 'add', '-A'])
            checked(['git', '-C', paseo_repo, 'commit', '-m', 'initial commit'])
            (paseo_repo / 'hello.txt').write_text('hello\npaseo\n')
            checked(['git', '-C', paseo_repo, 'add', 'hello.txt'])
            checked(['git', '-C', paseo_repo, 'commit', '-m', 'second commit'])
            (paseo_repo / 'ignored_dir').mkdir()
            (paseo_repo / 'ignored_dir' / 'secret.txt').write_text('x\n')
            (paseo_repo / 'debug.log').write_text('log\n')
            (paseo_repo / 'untracked.txt').write_text('brand new\n')

            def compare_paseo(*args, stdin=None, returncode=0):
                nonlocal total
                exp = subprocess.run(['git', '-C', str(paseo_repo), *args], input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                act = subprocess.run([str(binary), '-C', str(paseo_repo), *args], input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                assert exp.returncode == act.returncode == returncode, (args, exp.returncode, act.returncode, act.stderr)
                assert exp.stdout == act.stdout, (args, exp.stdout, act.stdout)
                total += 1

            # Version & global Paseo flags
            ver = checked([binary, '--version'])
            assert ver.startswith(b'git version ')
            total += 1

            compare_paseo(
                '--no-optional-locks',
                '--literal-pathspecs',
                '-c', 'core.fsmonitor=false',
                '-c', 'safe.bareRepository=explicit',
                '-c', 'diff.suppressBlankEmpty=false',
                '-c', 'maintenance.auto=false',
                '-c', 'gc.auto=0',
                '-c', 'fetch.writeCommitGraph=false',
                'status', '--porcelain=v2', '--branch', '--ahead-behind', '--untracked-files=normal',
            )
            compare_paseo('status', '--porcelain=v2', '--branch', '--no-ahead-behind', '--untracked-files=all', '-z')
            compare_paseo('status', '--porcelain=v1', '-z')
            compare_paseo('rev-parse', '--absolute-git-dir', '--git-common-dir')
            compare_paseo('rev-parse', '--symbolic-full-name', 'HEAD')
            compare_paseo('rev-parse', '--verify', '--quiet', ':0:hello.txt')
            compare_paseo('symbolic-ref', '--short', 'HEAD')
            compare_paseo('branch', '--show-current')
            compare_paseo('show-ref', '--verify', '--quiet', 'refs/heads/main')
            compare_paseo('show-ref', '--verify', '--quiet', 'refs/heads/missing', returncode=1)
            checked(['git', '-C', paseo_repo, 'update-ref', 'refs/remotes/origin/main', 'HEAD'])
            compare_paseo('show-ref', '--verify', '--quiet', '--', 'refs/remotes/origin/main')
            compare_paseo('show-ref', '--verify', '--quiet', '--', 'refs/remotes/origin/missing', returncode=1)
            compare_paseo('show-ref', '-q', '--verify', '--', 'refs/remotes/origin/main')
            compare_paseo('show-ref', '--verify', '--', 'refs/heads/main', 'refs/remotes/origin/main')
            compare_paseo('show-ref', '--verify', '--', 'refs/heads/missing', returncode=128)
            compare_paseo('show-ref', '--verify', '-q', '--', '--heads', returncode=1)
            compare_paseo('show-ref', '--', 'origin/main')
            compare_paseo('show-ref', '--', 'ain', returncode=1)
            compare_paseo('show-ref', '--heads', '--head', '--hash=12')
            assert checked([binary, '-C', paseo_repo, 'show-ref', '--branches']) == checked(
                ['git', '-C', paseo_repo, 'show-ref', '--heads']
            )
            total += 1
            compare_paseo('show-ref', 'origin/main', '--hash=12')
            compare_paseo('show-ref', '--quiet', '--no-quiet', '--verify', '--', 'refs/remotes/origin/main')
            compare_paseo('show-ref', '--verify', '--abbrev=12', '--', 'HEAD')
            checked(['git', '-C', paseo_repo, 'tag', '-a', 'show-ref-test', '-m', 'show-ref test'])
            compare_paseo('show-ref', '--tags', '-d')
            compare_paseo('show-ref', '--tags', '-s', '--dereference')
            compare_paseo('show-ref', '--exists', '--', 'refs/remotes/origin/main')
            compare_paseo('show-ref', '--exists', 'refs/remotes/origin/missing', returncode=2)
            compare_paseo(
                'show-ref', '--exclude-existing=refs/remotes/',
                stdin=b'refs/remotes/origin/main\nrefs/remotes/origin/new^{}\nrefs/heads/new\n',
            )
            broken_ref = paseo_repo / '.git/refs/heads/show-ref-broken'
            broken_ref.write_text('1234567890123456789012345678901234567890\n')
            compare_paseo('show-ref', '--exists', 'refs/heads/show-ref-broken')
            compare_paseo('show-ref', '--verify', '--quiet', '--', 'refs/heads/show-ref-broken', returncode=128)
            broken_ref.unlink()
            checked(['git', '-C', paseo_repo, 'pack-refs', '--all'])
            compare_paseo('show-ref', '--verify', '--quiet', '--', 'refs/remotes/origin/main')
            checked(['git', '-C', paseo_repo, 'update-ref', '-d', 'refs/remotes/origin/main'])
            checked(['git', '-C', paseo_repo, 'tag', '-d', 'show-ref-test'])
            compare_paseo('check-ref-format', 'refs/heads/main')
            compare_paseo('check-ref-format', 'refs/heads/bad..name', returncode=1)
            compare_paseo('merge-base', '--is-ancestor', '--', 'HEAD~1', 'HEAD')
            compare_paseo('rev-list', '--parents', '--max-count=1', '--end-of-options', 'HEAD')
            compare_paseo('rev-list', 'HEAD', '--not', '--remotes')
            compare_paseo('for-each-ref', '--format=%(refname)%00%(symref)%00%(upstream)%00%(upstream:remoteref)%00%(objectname)%00%(upstream:track,nobracket)', 'refs/heads/', 'refs/remotes/')
            compare_paseo('for-each-ref', '--sort=-committerdate', '--format=%(refname)%09%(committerdate:unix)%09%(objectname)', 'refs/heads/')
            compare_paseo('for-each-ref', '--format=%(refname:strip=2)%00%(worktreepath)', 'refs/heads/')
            compare_paseo('cat-file', '--batch-check=%(objectname)', stdin=b'HEAD\nHEAD:hello.txt\n:0:hello.txt\nmissing-ref\n')
            compare_paseo('cat-file', '--batch', stdin=b'HEAD:hello.txt\nmissing-ref\n')
            compare_paseo('hash-object', '--stdin-paths', stdin=b'hello.txt\nsub/nested.txt\n')
            compare_paseo('config', '--type=bool', '--get', 'core.bare')
            compare_paseo('show', 'HEAD:./hello.txt')
            compare_paseo('show', '--format=', '--diff-merges=first-parent', '--name-status', '-z', 'HEAD')
            compare_paseo('diff', '--no-ext-diff', '--no-textconv', '--src-prefix=a/', '--dst-prefix=b/', '--raw', '--no-abbrev', '-z', 'HEAD~1', 'HEAD')
            compare_paseo('diff', '--numstat', '-z', 'HEAD~1', 'HEAD')
            compare_paseo('diff', '-w', '--numstat', '-z', 'HEAD~1', 'HEAD')
            compare_paseo('diff', '--no-index', '--', '/dev/null', 'untracked.txt', returncode=1)
            compare_paseo('log', 'HEAD', '--max-count=2', '--root', '--diff-merges=first-parent', '--no-show-signature', '--no-relative', '-z', '--format=%x1e%H%x00%h%x00%an%x00%aI%x00%s', '--raw', '--numstat', '-M')
            compare_paseo('ls-files', '-o', '-i', '--directory', '--exclude-standard', '-z')
            compare_paseo('ls-files', '-z', '--', ':(literal)hello.txt')
            compare_paseo('ls-tree', '-r', '-z', 'HEAD', '--', ':(literal)sub/nested.txt')
            compare_paseo('check-ignore', '--stdin', '-z', stdin=b'debug.log\0hello.txt\0ignored_dir/secret.txt\0')
            compare_paseo('check-ignore', '--stdin', '-z', stdin=b'hello.txt\0', returncode=1)
            compare_paseo('check-attr', '--all', '-z', '--stdin', stdin=b'hello.txt\0app.bin\0')
            compare_paseo('worktree', 'list', '--porcelain', '-z')

            # GIT_INDEX_FILE + read-tree --empty + update-index -z --index-info
            tmp_idx = Path(scratch) / 'paseo-temp.index'
            env_idx = dict(os.environ)
            env_idx['GIT_INDEX_FILE'] = str(tmp_idx)
            subprocess.run([binary, '-C', paseo_repo, 'read-tree', '--empty'], check=True, env=env_idx)
            ls_tree_z = checked([binary, '-C', paseo_repo, 'ls-tree', '-r', '-z', 'HEAD'])
            subprocess.run([binary, '-C', paseo_repo, 'update-index', '-z', '--index-info'], input=ls_tree_z, check=True, env=env_idx)
            assert subprocess.run([binary, '-C', paseo_repo, 'write-tree'], check=True, stdout=subprocess.PIPE, env=env_idx).stdout == checked(['git', '-C', paseo_repo, 'rev-parse', 'HEAD^{tree}'])
            total += 1

            # update-ref --stdin -z
            head_oid_b = checked(['git', '-C', paseo_repo, 'rev-parse', 'HEAD']).strip()
            batch_in = b'create refs/heads/paseo-batch\0' + head_oid_b + b'\0delete refs/heads/paseo-batch\0' + head_oid_b + b'\0'
            subprocess.run([str(binary), '-C', str(paseo_repo), 'update-ref', '--stdin', '-z'], input=batch_in, check=True)
            assert run(['git', '-C', paseo_repo, 'show-ref', '--verify', '--quiet', 'refs/heads/paseo-batch']).returncode == 1
            total += 1

            # mv, rm --cached, reset HEAD -- <path>, checkout -- <path>, clean -fd -- <path>
            checked([binary, '-C', paseo_repo, 'mv', '--', 'sub/nested.txt', 'sub/moved.txt'])
            assert (paseo_repo / 'sub' / 'moved.txt').exists()
            checked([binary, '-C', paseo_repo, 'rm', '--cached', '-q', '--', 'sub/moved.txt'])
            checked([binary, '-C', paseo_repo, 'reset', '-q', 'HEAD', '--', 'sub/nested.txt'])
            checked([binary, '-C', paseo_repo, 'checkout', '-q', '--', 'sub/nested.txt'])
            checked([binary, '-C', paseo_repo, 'clean', '-fd', '-q', '--', 'sub/moved.txt'])
            assert (paseo_repo / 'sub' / 'nested.txt').exists()
            assert not (paseo_repo / 'sub' / 'moved.txt').exists()
            total += 1

            # stash push / list / pop
            (paseo_repo / 'hello.txt').write_text('stashed content\n')
            checked([binary, '-C', paseo_repo, 'stash', 'push', '-m', 'paseo-wip'])
            assert (paseo_repo / 'hello.txt').read_text() == 'hello\npaseo\n'
            stash_out = checked([binary, '-C', paseo_repo, 'stash', 'list', '--format=%gd%x00%s'])
            assert b'stash@{0}\x00On main: paseo-wip\n' == stash_out, stash_out
            checked([binary, '-C', paseo_repo, 'stash', 'pop', 'stash@{0}'])
            assert (paseo_repo / 'hello.txt').read_text() == 'stashed content\n'
            assert checked([binary, '-C', paseo_repo, 'stash', 'list']) == b''
            total += 1

            # submodule update --init --recursive (no-op when .gitmodules absent)
            checked([binary, '-C', paseo_repo, 'submodule', 'update', '--init', '--recursive'])
            total += 1

            # 1. Parent-directory discovery & GIT_CEILING_DIRECTORIES + stderr diagnostic
            assert checked([binary, '-C', paseo_repo / 'sub', 'rev-parse', '--show-toplevel']).strip() == str(paseo_repo.resolve()).encode()
            env_ceil = dict(os.environ)
            env_ceil['GIT_CEILING_DIRECTORIES'] = str(paseo_repo.resolve())
            ceil_res = subprocess.run([str(binary), '-C', str(paseo_repo / 'sub'), 'rev-parse', '--show-toplevel'], env=env_ceil, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            assert ceil_res.returncode != 0 and b'not a git repository' in ceil_res.stderr.lower(), ceil_res.stderr
            total += 2

            # 2. Bare repository rev-parse and worktree list --porcelain
            bare_repo = Path(scratch) / 'paseo-bare.git'
            checked(['git', 'init', '--bare', '-b', 'main', bare_repo])
            env_bare = dict(os.environ)
            env_bare['GIT_DIR'] = str(bare_repo)
            assert subprocess.run([str(binary), '-C', str(bare_repo), 'rev-parse', '--is-inside-work-tree'], env=env_bare, check=True, stdout=subprocess.PIPE).stdout == b'false\n'
            assert subprocess.run([str(binary), '-C', str(bare_repo), 'rev-parse', '--show-toplevel'], env=env_bare, stdout=subprocess.PIPE, stderr=subprocess.PIPE).returncode != 0
            assert subprocess.run([str(binary), '-C', str(bare_repo), 'rev-parse', '--git-common-dir'], env=env_bare, check=True, stdout=subprocess.PIPE).stdout.strip() == str(bare_repo.resolve()).encode()
            wt_bare_out = subprocess.run([str(binary), '-C', str(bare_repo), 'worktree', 'list', '--porcelain'], env=env_bare, check=True, stdout=subprocess.PIPE).stdout
            assert b'\nbare\n' in wt_bare_out, wt_bare_out
            total += 4

            # 3. Empty tree OID (4b825dc...) and tree OIDs in diff
            empty_tree = '4b825dc642cb6eb9a060e54bf8d69288fbee4904'
            compare_paseo('diff', '--name-status', empty_tree, 'HEAD')
            head_tree_oid = checked(['git', '-C', paseo_repo, 'rev-parse', 'HEAD^{tree}']).strip().decode()
            compare_paseo('diff', '--name-status', empty_tree, head_tree_oid)
            total += 2

            # 4. diff <rev> includes newly staged files in index
            (paseo_repo / 'newly_staged.txt').write_text('brand new staged file\n')
            checked(['git', '-C', paseo_repo, 'add', 'newly_staged.txt'])
            compare_paseo('diff', '--name-status', 'HEAD')
            checked(['git', '-C', paseo_repo, 'rm', '-f', 'newly_staged.txt'])
            total += 1

            # 5. -M rename detection & --diff-filter=R / RC across diff, show, and log
            checked(['git', '-C', paseo_repo, 'mv', 'sub/nested.txt', 'sub/renamed.txt'])
            compare_paseo('diff', '--cached', '-M', '--name-status', '-z')
            compare_paseo('diff', '--cached', '-M', '--diff-filter=R', '--name-status', '-z')
            compare_paseo('diff', '--cached', '-M', '--diff-filter=RC', '--patch')
            checked(['git', '-C', paseo_repo, 'commit', '-m', 'rename nested'])
            compare_paseo('show', 'HEAD', '--format=', '--name-status', '-z', '-M', '--diff-filter=R')
            compare_paseo('log', '-1', '--raw', '--numstat', '-M', '--format=%H')
            total += 5

            # 6. diff -w omits whitespace-only changes
            (paseo_repo / 'hello.txt').write_text('hello  \n  paseo\n')
            assert checked([binary, '-C', paseo_repo, 'diff', '-w', '--name-status']) == b''
            assert checked([binary, '-C', paseo_repo, 'diff', '-w', '--patch']) == b''
            checked(['git', '-C', paseo_repo, 'checkout', '--', 'hello.txt'])
            total += 2

            # 7. Exact stderr diagnostics matched by Paseo
            show_missing = subprocess.run([str(binary), '-C', str(paseo_repo), 'show', 'HEAD:./paseo.json'], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            assert show_missing.returncode == 128 and b"does not exist in 'HEAD'" in show_missing.stderr, show_missing.stderr
            unborn_repo = Path(scratch) / 'paseo-unborn'
            checked(['git', 'init', '-b', 'main', unborn_repo])
            diff_unborn = subprocess.run([str(binary), '-C', str(unborn_repo), 'diff', '--name-status', 'HEAD'], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            assert diff_unborn.returncode == 128 and b"ambiguous argument 'HEAD'" in diff_unborn.stderr, diff_unborn.stderr
            total += 2

            # 8. check-ignore leading ./ stripping & -c core.ignoreCase=true
            ci_dot = subprocess.run([str(binary), '-C', str(paseo_repo), 'check-ignore', '--stdin', '-z'], input=b'./debug.log\0./hello.txt\0', stdout=subprocess.PIPE, check=True)
            assert ci_dot.stdout == b'./debug.log\0', ci_dot.stdout
            ci_icase = subprocess.run([str(binary), '-C', str(paseo_repo), '-c', 'core.ignoreCase=true', 'check-ignore', '--stdin', '-z'], input=b'./DEBUG.LOG\0./HELLO.TXT\0', stdout=subprocess.PIPE, check=True)
            assert ci_icase.stdout == b'./DEBUG.LOG\0', ci_icase.stdout
            total += 2

            # 9. config --list --show-origin -z with GIT_CONFIG_GLOBAL & GIT_CONFIG_NOSYSTEM=1
            fake_global = Path(scratch) / 'paseo-global.gitconfig'
            fake_global.write_text('[user]\n\tname = Paseo Global\n')
            env_cfg = dict(os.environ)
            env_cfg['GIT_CONFIG_GLOBAL'] = str(fake_global)
            env_cfg['GIT_CONFIG_NOSYSTEM'] = '1'
            cfg_out = subprocess.run([str(binary), '-C', str(paseo_repo), 'config', '--list', '--show-origin', '-z'], env=env_cfg, stdout=subprocess.PIPE, check=True).stdout
            assert f'file:{fake_global}\x00user.name\nPaseo Global\x00'.encode() in cfg_out, cfg_out
            total += 1

            # 10. update-ref --stdin -z atomic validation (mid-batch CAS failure mutates nothing)
            head_oid_b2 = checked(['git', '-C', paseo_repo, 'rev-parse', 'HEAD']).strip()
            bad_batch = b'create refs/heads/paseo-atomic-ok\0' + head_oid_b2 + b'\0update refs/heads/nonexistent-cas\0' + head_oid_b2 + b'\0' + head_oid_b2 + b'\0'
            assert subprocess.run([str(binary), '-C', str(paseo_repo), 'update-ref', '--stdin', '-z'], input=bad_batch, stdout=subprocess.PIPE, stderr=subprocess.PIPE).returncode != 0
            assert run(['git', '-C', paseo_repo, 'show-ref', '--verify', '--quiet', 'refs/heads/paseo-atomic-ok']).returncode == 1
            total += 1

            # 11. ls-remote outside a Git repo + GIT_CONFIG_COUNT url.<real>.insteadOf + clone origin/HEAD
            non_repo = Path(scratch) / 'not-a-repo'
            non_repo.mkdir()
            env_instead = dict(os.environ)
            env_instead['GIT_CONFIG_COUNT'] = '1'
            env_instead['GIT_CONFIG_KEY_0'] = f'url.{url}.insteadOf'
            env_instead['GIT_CONFIG_VALUE_0'] = 'https://paseo.invalid/plugin.git'
            ls_out = subprocess.run([str(binary), '-C', str(non_repo), 'ls-remote', '--symref', '--', 'https://paseo.invalid/plugin.git'], env=env_instead, stdout=subprocess.PIPE, check=True).stdout
            assert b'refs/heads/main' in ls_out, ls_out
            paseo_clone = Path(scratch) / 'paseo-plugin-clone'
            subprocess.run([str(binary), 'clone', '--no-checkout', '--filter=blob:none', '--', 'https://paseo.invalid/plugin.git', str(paseo_clone)], env=env_instead, check=True)
            assert checked([binary, '-C', paseo_clone, 'rev-parse', '--verify', 'refs/remotes/origin/HEAD^{commit}']).strip() != b''
            total += 2

            # 12. Quarantined fetch --dry-run --porcelain with GIT_OBJECT_DIRECTORY & GIT_ALTERNATE_OBJECT_DIRECTORIES
            q_clone = Path(scratch) / 'paseo-qfetch'
            checked(['git', 'clone', '-q', url, q_clone])
            # Delete a remote tracking ref locally so fetch plans a '*' update
            checked(['git', '-C', q_clone, 'update-ref', '-d', 'refs/remotes/origin/main'])
            q_obj_dir = q_clone / '.git' / 'objects'
            q_stage = q_obj_dir / 'tmp_objdir-paseo-fetch-test'
            q_stage.mkdir()
            env_q = dict(os.environ)
            env_q['GIT_OBJECT_DIRECTORY'] = str(q_stage)
            env_q['GIT_ALTERNATE_OBJECT_DIRECTORIES'] = f'"{q_obj_dir}"'
            q_plan = subprocess.run([str(binary), '-C', str(q_clone), 'fetch', '--dry-run', '--porcelain', '--no-recurse-submodules', 'origin'], env=env_q, stdout=subprocess.PIPE, check=True).stdout
            assert b'refs/remotes/origin/main' in q_plan, q_plan
            # --dry-run must NOT have mutated refs/remotes/origin/main!
            assert run(['git', '-C', q_clone, 'show-ref', '--verify', '--quiet', 'refs/remotes/origin/main']).returncode == 1
            total += 2

            # 13. status --porcelain & --porcelain=v2 unmerged conflicts (UU / u UU)
            conf_repo = Path(scratch) / 'paseo-conflict'
            checked(['git', 'init', '-b', 'main', conf_repo])
            checked(['git', '-C', conf_repo, 'config', 'user.email', 't@example.com'])
            checked(['git', '-C', conf_repo, 'config', 'user.name', 'T'])
            (conf_repo / 'c.txt').write_text('base\n')
            checked(['git', '-C', conf_repo, 'add', 'c.txt'])
            checked(['git', '-C', conf_repo, 'commit', '-m', 'base'])
            checked(['git', '-C', conf_repo, 'checkout', '-b', 'side'])
            (conf_repo / 'c.txt').write_text('theirs\n')
            checked(['git', '-C', conf_repo, 'commit', '-am', 'theirs'])
            checked(['git', '-C', conf_repo, 'checkout', 'main'])
            (conf_repo / 'c.txt').write_text('ours\n')
            checked(['git', '-C', conf_repo, 'commit', '-am', 'ours'])
            assert run([binary, '-C', conf_repo, 'merge', 'side']).returncode == 1
            st_v1 = checked([binary, '-C', conf_repo, 'status', '--porcelain'])
            assert st_v1 == b'UU c.txt\n', st_v1
            st_v2 = checked([binary, '-C', conf_repo, 'status', '--porcelain=v2'])
            assert st_v2.startswith(b'u UU N... '), st_v2
            total += 2

            assert run([binary, 'archive']).returncode != 0
            assert run([binary, '-C', destination, 'rebase', 'main']).returncode != 0
            assert run([binary, '-C', destination, 'tag', '-f', 'v9.9.9']).returncode != 0
            total += 21
        finally:
            server.shutdown()
            worker.join()
            server.server_close()
        print(f'{total} conformance checks passed')

if __name__ == '__main__':
    main()
