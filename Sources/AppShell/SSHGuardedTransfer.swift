import CoreModel
import Foundation

// A portable SSH filesystem has no atomic replace-if-version-matches. Publish a
// complete private file with link(2); an occupied name is never opened for writing.
enum SSHGuardedTransfer {
    static let endpoint = #"""
import hashlib, os, stat, sys, tempfile

def parent(path):
    parts = path.split('/')
    if parts.pop(0) or not parts or any(p in ('', '.', '..') for p in parts):
        raise ValueError('absolute file path required')
    os.chdir('/')
    for part in parts[:-1]:
        fd = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW)
        os.fchdir(fd)
        os.close(fd)
    return parts[-1]

def copy_exact(src, dst, remaining):
    digest = hashlib.sha256()
    while remaining:
        block = src.read(min(remaining, 256 * 1024))
        if not block: raise EOFError()
        dst.write(block)
        digest.update(block)
        remaining -= len(block)
    return digest.digest()

def send(path, out):
    fd = os.open(parent(path), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as src:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode): raise ValueError('regular file required')
        out.write(b'RCF1' + info.st_size.to_bytes(8, 'big'))
        digest = copy_exact(src, out, info.st_size)
        if os.fstat(fd).st_ctime_ns != info.st_ctime_ns: raise ValueError('source changed')
        out.write(digest)
        out.flush()

def receive(path, src, sender_ok):
    leaf = parent(path)
    header = src.read(12)
    if len(header) != 12 or header[:4] != b'RCF1': raise ValueError('invalid transfer')
    stage = os.path.basename(tempfile.mkdtemp(dir='.', prefix='.rc-ssh-'))
    directory = os.open(stage, os.O_NOFOLLOW | os.O_DIRECTORY)
    created = False
    try:
        fd = os.open('payload', os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600, dir_fd=directory)
        created = True
        with os.fdopen(fd, 'wb') as dst:
            digest = copy_exact(src, dst, int.from_bytes(header[4:], 'big'))
            if src.read(32) != digest or src.read(1) or not sender_ok(): raise ValueError('unconfirmed transfer')
            dst.flush()
            os.fsync(fd)
        os.link('payload', leaf, src_dir_fd=directory, follow_symlinks=False)
    finally:
        if created: os.unlink('payload', dir_fd=directory)
        try:
            if os.path.samestat(os.fstat(directory), os.lstat(stage)): os.rmdir(stage)
        finally: os.close(directory)
"""#

    static let driver = #"""
import base64, subprocess, sys
endpoint, direction, local, remote = sys.argv[1:5]
exec(endpoint)
upload = direction == 'upload'
remote_main = '''
import base64
path = os.fsdecode(base64.b64decode(sys.argv[2], validate=True))
try:
    if sys.argv[1] == 'send': send(path, sys.stdout.buffer)
    else:
        receive(path, sys.stdin.buffer, lambda: True)
        print('RCF1 committed')
except FileExistsError: sys.exit(73)
except Exception: sys.exit(74)
'''
code = base64.b64encode((endpoint + remote_main).encode()).decode('ascii')
path = base64.b64encode(os.fsencode(remote)).decode('ascii')
command = "exec python3 -I -c 'import base64;exec(base64.b64decode(\"" + code + "\"))' " + ('receive ' if upload else 'send ') + path
with subprocess.Popen(sys.argv[5:] + [command], stdin=subprocess.PIPE if upload else subprocess.DEVNULL, stdout=subprocess.PIPE) as peer:
    try:
        if upload:
            try: send(local, peer.stdin)
            finally: peer.stdin.close()
            ack = peer.stdout.read(16)
            peer.stdout.close()
            status = peer.wait()
            if status == 73: sys.exit(73)
            if status or ack != b'RCF1 committed\n': sys.exit(75)
        else: receive(local, peer.stdout, lambda: peer.wait() == 0)
    except FileExistsError: sys.exit(73)
    except BrokenPipeError: sys.exit(75 if upload else 74)
    finally:
        if peer.poll() is None: peer.kill()
"""#

    static func arguments(upload: Bool, local: String, remote: String, profile: SSHHostProfile) -> [String] {
        let ssh = SSHCommandBuilder.sshArguments(for: profile).dropLast()
        return ["-I", "-c", driver, endpoint, upload ? "upload" : "download", local, remote, "/usr/bin/ssh", "-T"]
            + ssh + ["--", profile.destination]
    }
}
