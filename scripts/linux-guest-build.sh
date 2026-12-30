#!/usr/bin/env bash
# Full sheng macOS-lab build inside the iDroid macOS guest.
#
# Executed by .github/workflows/linux-macos-lab.yml after the Linux host has
# checked out device/UniXNU/NativeMetal/uefi-sheng into /work/workspace and
# restored the same build caches used by macos-lab.yml.
set -euo pipefail

: "${OS_PROFILE:?OS_PROFILE is required}"
: "${PAGE_SIZE:?PAGE_SIZE is required}"
: "${RAM_TARGET:?RAM_TARGET is required}"
: "${ROOT_STORAGE:?ROOT_STORAGE is required}"
: "${WORK_DIR:?WORK_DIR is required}"
: "${DEFCONFIG:?DEFCONFIG is required}"

export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export HOME=/var/root
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1
export HOMEBREW_NO_ANALYTICS=1
export HOMEBREW_NO_ENV_HINTS=1
export UNIXNU_IPSW_JOBS="${UNIXNU_IPSW_JOBS:-16}"
export UNIXNU_ROOT=/work/workspace/UniXNU

echo "[linux-guest-lab] guest environment:"
uname -a || true
sw_vers || true
xcodebuild -version || true

# iDroid runs guest commands as root. Homebrew permits root only in
# CI/container environments; mark the guest rootfs as such.
touch /.dockerenv 2>/dev/null || echo "[linux-guest-lab] warning: cannot write /.dockerenv" >&2

export PATH="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin:/Applications/Xcode.app/Contents/Developer/usr/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

if command -v xcrun >/dev/null 2>&1; then
  MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
  if [ -n "$MACOS_SDK" ] && [ -d "$MACOS_SDK/usr/include" ]; then
    # 仅用于 firmware.py 构建 UEFI BaseTools 主机工具，避免全局 CPATH 污染 XNU 内核头文件。
    export UNIXNU_MACOS_SDKROOT="$MACOS_SDK"
    echo "[linux-guest-lab] macOS SDKROOT for UEFI BaseTools: $UNIXNU_MACOS_SDKROOT"
  fi
fi

if [ ! -x /opt/homebrew/bin/brew ]; then
  echo "[linux-guest-lab] installing Homebrew inside the macOS guest..."
  if ! NONINTERACTIVE=1 CI=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"; then
    echo "[linux-guest-lab] Homebrew installer failed; trying a direct clone fallback..." >&2
    mkdir -p /opt/homebrew
    git clone --depth 1 https://github.com/Homebrew/brew /opt/homebrew
  fi
fi

eval "$(/opt/homebrew/bin/brew shellenv)"
export PATH="/opt/homebrew/opt/python@3.13/libexec/bin:/opt/homebrew/bin:/opt/homebrew/sbin:$PATH"
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1
export HOMEBREW_NO_ANALYTICS=1
export HOMEBREW_NO_ENV_HINTS=1

# iDroid 的 macOS guest 在 Homebrew 7 的 inherited_sandbox? 检查中会误判为
# 已有 sandbox 且可写 /opt/homebrew/bin/brew，导致 bottle 解包直接报错。
# 这里禁用 Homebrew 自身的 sandbox，避免它在 iDroid 内嵌套 sandbox。
for sandbox_file in \
  /opt/homebrew/Library/Homebrew/sandbox.rb \
  /opt/homebrew/Library/Homebrew/sandbox/executables.rb; do
  if [ -f "${sandbox_file}" ] && ! grep -q "iDroid-disable-homebrew-sandbox" "${sandbox_file}"; then
    awk '
      /def self\.inherited_sandbox\?/ { print; print "    return false # iDroid-disable-homebrew-sandbox"; next }
      /def self\.use_for\?/ { print; print "    return false # iDroid-disable-homebrew-sandbox"; next }
      { print }
    ' "${sandbox_file}" > "${sandbox_file}.tmp"
    mv "${sandbox_file}.tmp" "${sandbox_file}"
  fi
done

echo "[linux-guest-lab] installing build dependencies..."
echo "[linux-guest-lab] Homebrew: $(brew --version | head -n 1)"
brew install \
  dtc llvm lld cmake mtools ninja bison pkgconf rustup unifdef zstd \
  openssl@3 glslang blacktop/tap/ipsw python@3.13

LLVM_PREFIX="$(brew --prefix llvm)"
LLD_PREFIX="$(brew --prefix lld)"
BISON_PREFIX="$(brew --prefix bison)"
PYTHON_PREFIX="$(brew --prefix python@3.13)"
RUSTUP_PREFIX="$(brew --prefix rustup)"

TOOLCHAIN_DIR="/work/workspace/uefi-toolchain"
mkdir -p "$TOOLCHAIN_DIR"
for name in clang llvm-lib llvm-rc llvm-nm llvm-objcopy; do
  ln -sf "$LLVM_PREFIX/bin/$name" "$TOOLCHAIN_DIR/$name"
done
ln -sf "$LLD_PREFIX/bin/lld-link" "$TOOLCHAIN_DIR/lld-link"

export CLANG_BIN="$TOOLCHAIN_DIR/"
export NATIVE_METAL_DIR="/work/workspace/NativeMetal"
export UNIXNU_NATIVEMETAL_DIR="/work/workspace/NativeMetal"
export PATH="$HOME/.cargo/bin:$RUSTUP_PREFIX/bin:$BISON_PREFIX/bin:$PYTHON_PREFIX/libexec/bin:/opt/homebrew/bin:$PATH"

python3 --version
python3 - <<'PY'
import sys
if sys.version_info < (3, 11):
    raise SystemExit(f'unixnu needs Python 3.11+, got {sys.version}')
PY

RUST_CHANNEL="stable"
if [ -f "/work/workspace/NativeMetal/rust-toolchain.toml" ]; then
  PARSED="$(python3 - <<'PY'
import tomllib
from pathlib import Path
tc = tomllib.loads(Path('/work/workspace/NativeMetal/rust-toolchain.toml').read_text()).get('toolchain', {})
print(tc.get('channel', 'stable'))
PY
)"
  [ -n "$PARSED" ] && RUST_CHANNEL="$PARSED"
fi
rustup toolchain install "$RUST_CHANNEL" --profile minimal --component rust-src
rustup default "$RUST_CHANNEL"

# Homebrew 的 rustup 是 keg-only，且默认不会生成 ~/.cargo/bin 下的 rustc/cargo 代理。
# 直接使用 rustup 安装好的 toolchain bin 目录，保证 rustc/cargo 在 PATH 中。
RUST_BIN_DIR="$(dirname "$(rustup which rustc)")"
export PATH="$RUST_BIN_DIR:$PATH"
echo "[linux-guest-lab] rustc: $(rustc --version)"
echo "[linux-guest-lab] cargo: $(cargo --version)"

# In the root guest, make sudo transparent if setuid sudo is unavailable.
if ! sudo -n true >/dev/null 2>&1; then
  cat > /opt/homebrew/bin/sudo <<'EOF'
#!/bin/sh
exec "$@"
EOF
  chmod +x /opt/homebrew/bin/sudo
fi

ok=1
for t in clang xcodebuild make git ninja cmake dtc fdtget fdtput aea compression_tool \
         mformat mcopy ipsw unifdef zstd python3 rustc cargo; do
  if ! command -v "$t" >/dev/null 2>&1; then
    echo "missing tool: $t" >&2
    ok=0
  fi
done
for t in lld-link llvm-lib llvm-rc llvm-nm llvm-objcopy; do
  if [ ! -x "$TOOLCHAIN_DIR/$t" ]; then
    echo "missing LLVM tool: $t" >&2
    ok=0
  fi
done
[ "$ok" = 1 ]

export UNIXNU_UNIQUE_CHIP_ID="${UNIXNU_UNIQUE_CHIP_ID:-00000001}"
if [ -z "${UNIXNU_LAB_PASSWORD:-}" ]; then
  export UNIXNU_LAB_PASSWORD="password"
  echo "::warning::UNIXNU_LAB_PASSWORD is not set; using public default password 'password' for user 'unixnu'. Change it after first login!"
fi

echo "[linux-guest-lab] Python: $(python3 --version 2>&1)"

# iDroid 的 hdiutil attach 已经会把 DMG 解包挂载到 /Volumes/<name>，
# 但 diskutil mount 尚未实现，脚本会报 "Failed to find disk /dev/diskXsY"。
# 这里提供一个 diskutil shim：mount 时把请求的临时挂载点做成指向
# /Volumes/<name> 的符号链接，unmount 时移除链接。
# 注意：iDroid 的 /usr 是只读的，必须放在可写的 /opt/homebrew/bin。
SHIM_DIR="$(brew --prefix)/bin"
cat > "$SHIM_DIR/diskutil" <<'EOF'
#!/usr/bin/env python3
import os
import pathlib
import plistlib
import subprocess
import sys


def hdiutil_info():
    out = subprocess.check_output(['/usr/bin/hdiutil', 'info', '-plist'])
    return plistlib.loads(out)


def find_entity(target):
    for image in hdiutil_info().get('images', []):
        for entity in image.get('system-entities', []):
            if entity.get('dev-entry') == target or entity.get('mount-point') == target:
                return image, entity
    return None, None


def do_mount(args):
    point = None
    device = None
    i = 0
    while i < len(args):
        arg = args[i]
        if arg in ('-mountPoint', '-mountpoint'):
            point = args[i + 1] if i + 1 < len(args) else None
            i += 2
        elif arg.startswith('-'):
            i += 1
        else:
            device = arg
            i += 1
    if not point or not device:
        print('diskutil shim: mount requires -mountPoint and device', file=sys.stderr)
        return 1
    _, entity = find_entity(device)
    if not entity or not entity.get('mount-point'):
        print(f'Failed to find disk {device}', file=sys.stderr)
        return 1
    target = pathlib.Path(entity['mount-point'])
    link = pathlib.Path(point)
    if link.is_symlink() or link.is_file():
        link.unlink()
    elif link.exists():
        try:
            link.rmdir()
        except OSError:
            pass
    if not link.exists():
        os.symlink(str(target), str(link))
    return 0


def do_unmount(args):
    for arg in args:
        if arg.startswith('-'):
            continue
        link = pathlib.Path(arg)
        if link.is_symlink():
            link.unlink()
        return 0
    return 0


def do_info(args):
    target = None
    for arg in args:
        if not arg.startswith('-') and arg not in ('readOnly', 'readonly'):
            target = arg
    if not target:
        return 1
    image, entity = find_entity(target)
    if not entity:
        return 1
    device = entity.get('dev-entry', target)
    whole = device
    if whole.startswith('/dev/disk'):
        whole = '/dev/' + whole.rsplit('s', 1)[0] if 's' in whole else whole
    data = {
        'DeviceIdentifier': pathlib.Path(device).name,
        'DeviceNode': device,
        'ParentWholeDisk': pathlib.Path(whole).name,
        'WholeDisk': device == whole,
        'MountPoint': entity.get('mount-point', ''),
        'BusProtocol': 'Disk Image',
        'Writable': False,
        'Content': entity.get('content-hint', ''),
    }
    sys.stdout.write(plistlib.dumps(data).decode())
    return 0


def main():
    if len(sys.argv) < 2:
        return 1
    verb = sys.argv[1]
    args = sys.argv[2:]
    if verb == 'mount':
        return do_mount(args)
    if verb in ('unmount', 'eject'):
        return do_unmount(args)
    if verb == 'info':
        return do_info(args)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
EOF
chmod +x "$SHIM_DIR/diskutil"

echo "[linux-guest-lab] preparing UniXNU configuration and installation inputs..."
cd /work/workspace/UniXNU
./unixnu defconfig "$DEFCONFIG" -D ../device --os macos-27
./unixnu fetch --os macos-27
# iDroid 不支持 hdiutil imageinfo，也没有 /dev/rdisk 原始块设备；
# 但 ipsw.py 在 Darwin 下需要 /usr/bin/aea 解密 AEA，因此只把
# userdata.py 的平台判断改成 Linux，让它走纯 Python udif.py。
python3 - <<'PY'
import os
import re
from pathlib import Path
p = Path('/work/workspace/UniXNU/scripts/unixnu/userdata.py')
s = p.read_text()
s = s.replace('platform.system()', "'Linux'")
p.write_text(s)

p = Path('/work/workspace/UniXNU/scripts/build-native-metal-plugin.py')
s = p.read_text()
old_venv = "        run([sys.executable, '-m', 'venv', venv])"
new_venv = "        run([sys.executable, '-m', 'venv', '--without-pip', venv])"
old_pip = "        run([venv_py, '-m', 'pip', 'install', '-r', ROOT / 'scripts/requirements-adreno-compiler.txt'])"
new_pip = """        site = subprocess.check_output(
            [str(venv_py), '-c', 'import sysconfig; print(sysconfig.get_path(\"purelib\"))'],
            text=True,
        ).strip()
        env = os.environ.copy()
        env['PIP_BREAK_SYSTEM_PACKAGES'] = '1'
        run([sys.executable, '-m', 'pip', 'install', '--break-system-packages', '--target', site,
             '-r', ROOT / 'scripts/requirements-adreno-compiler.txt'], env=env)
        meson = venv / 'bin/meson'
        if not meson.exists():
            meson.write_text('#!/bin/sh\\nexec ' + str(venv_py) + ' -m mesonbuild.mesonmain \"$@\"\\n')
            meson.chmod(0o755)"""
if old_venv not in s or old_pip not in s:
    raise SystemExit('unexpected build-native-metal-plugin.py venv block')
s = s.replace(old_venv, new_venv).replace(old_pip, new_pip)
p.write_text(s)

p = Path('/work/workspace/UniXNU/scripts/unixnu/firmware.py')
s = p.read_text()
old_make = "        run(['make', '-C', tools / 'Source/C', f'-j{ctx.jobs}'], log_file=ctx.logs / 'basetools.log')"
new_make = """        basetools_env = dict(os.environ)
        sdkroot = os.environ.get('UNIXNU_MACOS_SDKROOT') or ''
        if sdkroot:
            basetools_env.setdefault('SDKROOT', sdkroot)
            basetools_env['CPATH'] = sdkroot + '/usr/include' + (':' + basetools_env['CPATH'] if basetools_env.get('CPATH') else '')
        run(['make', '-C', tools / 'Source/C', f'-j{ctx.jobs}'], log_file=ctx.logs / 'basetools.log', env=basetools_env)"""
if old_make not in s:
    raise SystemExit('unexpected firmware.py BaseTools make block')
p.write_text(s.replace(old_make, new_make))

p = Path('/work/workspace/UniXNU/package/build.sh')
s = p.read_text()
pkg_pattern = re.compile(r'^([ \t]*)make -C "\$EDK2/BaseTools/Source/C" (.*)$', re.M)
if len(pkg_pattern.findall(s)) != 1:
    raise SystemExit('unexpected package/build.sh BaseTools make block')
def pkg_repl(m):
    indent, tail = m.group(1), m.group(2)
    return '\n'.join([
        f'{indent}# macOS 宿主缺少系统头文件（assert.h 等），仅给 BaseTools 主机工具注入 SDK 环境；',
        f'{indent}# 不要影响后面的 EDK2 AArch64 UEFI 交叉编译。',
        f'{indent}if [ -n "${{UNIXNU_MACOS_SDKROOT:-}}" ]; then',
        f'{indent}  SDKROOT="$UNIXNU_MACOS_SDKROOT" CPATH="$UNIXNU_MACOS_SDKROOT/usr/include${{CPATH:+:$CPATH}}" make -C "$EDK2/BaseTools/Source/C" {tail}',
        f'{indent}else',
        f'{indent}  make -C "$EDK2/BaseTools/Source/C" {tail}',
        f'{indent}fi',
    ])
p.write_text(pkg_pattern.sub(pkg_repl, s))

# v1.0.2 的 build-boot-runtime.py 仍用 hdiutil attach -mountpoint <非 /Volumes 路径>，
# iDroid 只允许挂载到 /Volumes。这里改用 -nomount + diskutil shim 挂载到临时挂载点，
# 与后续 UniXNU 版本的 os_mount 实现一致。
old_mount = """    attached = plistlib.loads(subprocess.check_output(['hdiutil', 'attach', '-readonly', '-nobrowse',
                                                       '-mountpoint', str(mount), '-plist', str(image)]))
    device = attached['system-entities'][0]['dev-entry']
    try:
        yield mount
    finally:
        run('hdiutil', 'detach', device)"""
new_mount = """    attached = plistlib.loads(subprocess.check_output(['hdiutil', 'attach', '-readonly', '-nobrowse',
                                                       '-noverify', '-nomount', '-plist', str(image)]))
    volume = next((item.get('dev-entry') for item in attached.get('system-entities', [])
                   if item.get('potentially-mountable') and item.get('dev-entry')), None)
    device = attached['system-entities'][0]['dev-entry']
    if not volume:
        subprocess.run(['hdiutil', 'detach', device, '-force'],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        raise SystemExit(f'{image}: no mountable APFS volume in OS image')
    try:
        subprocess.run(['diskutil', 'mount', 'readOnly', '-mountPoint', str(mount), str(volume)],
                       check=True, stdout=subprocess.DEVNULL)
        yield mount
    finally:
        subprocess.run(['diskutil', 'unmount', str(mount), 'force'],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        subprocess.run(['hdiutil', 'detach', device, '-force'],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)"""
mount_paths = [
    Path('/work/workspace/UniXNU/scripts/build-boot-runtime.py'),
    Path('/work/workspace') / os.environ['WORK_DIR'] / 'tree/scripts/build-boot-runtime.py',
]
patched = 0
for mount_path in mount_paths:
    if mount_path.is_file():
        mount_text = mount_path.read_text()
        if old_mount in mount_text:
            mount_path.write_text(mount_text.replace(old_mount, new_mount))
            patched += 1
if not patched:
    raise SystemExit('unexpected build-boot-runtime.py os_mount block')
PY
if [ "$ROOT_STORAGE" = true ]; then
  python3 ../device/scripts/prepare-macos-install.py
else
  python3 ../device/scripts/prepare-macos-install.py --reuse-policies
fi

echo "[linux-guest-lab] building boot/payload/kernel images..."
cd /work/workspace/device
scripts/package.sh \
  --os macos-27 \
  --page-size "$PAGE_SIZE" \
  --ram "$RAM_TARGET" \
  --gpu-backend native \
  --unixnu ../UniXNU \
  --uefi ../uefi-sheng

if [ "$ROOT_STORAGE" = true ]; then
  echo "[linux-guest-lab] building userdata root storage..."
  cd /work/workspace/UniXNU
  # userdata.py 已改为 Linux 分支，使用纯 Python udif.py。
  python3 - <<'PY'
import subprocess, sys
sys.path.insert(0, 'scripts')
from unixnu.cli import parser
from unixnu.config import Context

ctx = Context(parser().parse_args(['build', 'userdata', '-D', '../device', '--os', 'macos-27']))
objects = []
for window in ctx.board['userdata']['windows']:
    name = window['name']
    objects += ['--object', f'{name}.vroot={ctx.tree}/build/verified-root-{name}/hashes.bin']
subprocess.run(['./unixnu', 'build', 'userdata', '--os', 'macos-27', *objects], check=True)
PY
fi

echo "[linux-guest-lab] staging artifacts..."
ARTIFACTS=/work/workspace/artifacts
mkdir -p "$ARTIFACTS"
WORK_ABS="/work/workspace/$WORK_DIR"
cp "$WORK_ABS"/boot/boot*.img \
   "$WORK_ABS"/payload/payload.img \
   "$WORK_ABS"/kernel/kernel.macho \
   "$WORK_ABS"/package.manifest.json \
   "$ARTIFACTS/"
if [ -f "$WORK_ABS/runtime/data.dbr" ]; then
  cp "$WORK_ABS/runtime/data.dbr" "$ARTIFACTS/"
fi
if [ "$ROOT_STORAGE" = true ] && [ -f "$WORK_ABS/userdata/userdata-root.img" ]; then
  cp "$WORK_ABS/userdata/userdata-root.json" "$ARTIFACTS/"
  zstd -T0 -3 --sparse "$WORK_ABS/userdata/userdata-root.img" -o "$ARTIFACTS/userdata-root.img.zst"
fi
echo "[linux-guest-lab] build finished"
