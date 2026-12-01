#!/usr/bin/env python3
"""Build MBR + FAT32 + Btrfs disk image without mounts or privileged Docker."""
import os,sys,struct,subprocess,shutil,tempfile,stat
from pathlib import Path
root=Path(sys.argv[1]); out=Path(sys.argv[2]); gib=int(sys.argv[3]); mib=1024*1024
size=gib*1024*mib; boot_start=mib; boot_size=512*mib; root_start=boot_start+boot_size; root_size=size-root_start
if gib < 8 or root_size < 2*1024*mib: raise SystemExit('Use an image size of at least 8 GiB')
out.parent.mkdir(parents=True,exist_ok=True)
with tempfile.TemporaryDirectory() as td:
    boot=Path(td)/'boot.fat'; ext=Path(td)/'root.btrfs'
    with open(boot,'wb') as f: f.truncate(boot_size)
    subprocess.run(['mformat','-i',str(boot),'-F','-v','ALARMBOOT','::'],check=True)
    # Copy files one at a time, preserving directory hierarchy; FAT does not support symlinks.
    for directory,dirs,files in os.walk(root/'boot'):
        rel=Path(directory).relative_to(root/'boot')
        if str(rel)!='.': subprocess.run(['mmd','-i',str(boot),'::/'+str(rel).replace('\\','/')],check=True,stdout=subprocess.DEVNULL)
        for filename in files:
            src=Path(directory)/filename
            if src.is_symlink():
                resolved=src.resolve()
                if not resolved.is_file(): continue
                src=resolved
            dst='::/'+str(rel/filename) if str(rel)!='.' else '::/'+filename
            subprocess.run(['mcopy','-i',str(boot),'-o',str(src),dst],check=True,stdout=subprocess.DEVNULL)
    # Copy only persistent filesystem objects. GnuPG creates Unix sockets
    # during pacman-key initialization; those cannot be copied into an image.
    # Never follow symlinks, and do not include runtime mountpoints.
    staging=Path(td)/'staging'; staging.mkdir()
    def copy_persistent(source, target):
        info=source.lstat(); mode=info.st_mode
        if stat.S_ISLNK(mode):
            target.symlink_to(os.readlink(source))
        elif stat.S_ISDIR(mode):
            target.mkdir(exist_ok=True)
            for child in source.iterdir():
                copy_persistent(child,target/child.name)
        elif stat.S_ISREG(mode):
            shutil.copy2(source,target,follow_symlinks=False)
        elif stat.S_ISSOCK(mode) or stat.S_ISFIFO(mode) or stat.S_ISCHR(mode) or stat.S_ISBLK(mode):
            return
        else:
            raise RuntimeError(f'Unexpected filesystem object: {source}')
        os.chown(target,info.st_uid,info.st_gid,follow_symlinks=False)
        if not stat.S_ISLNK(mode):
            shutil.copystat(source,target,follow_symlinks=False)
    for entry in root.iterdir():
        if entry.name not in ('boot','dev','proc','sys','run','tmp'):
            copy_persistent(entry,staging/entry.name)
    for directory in ('boot','dev','proc','sys','run','tmp'):
        (staging/directory).mkdir(exist_ok=True)
    (staging/'tmp').chmod(0o1777)
    with open(ext,'wb') as f: f.truncate(root_size)
    subprocess.run(['mkfs.btrfs','-f','-L','ALARMROOT','--rootdir',str(staging),str(ext)],check=True)
    if ext.stat().st_size != root_size:
        raise SystemExit(f'Btrfs image size {ext.stat().st_size} differs from partition size {root_size}; increase IMAGE_SIZE_GIB')
    subprocess.run(['btrfs','check','--readonly',str(ext)],check=True)
    if boot.stat().st_size != boot_size:
        raise SystemExit('FAT image size mismatch')
    partial=out.with_suffix('.img.partial')
    with open(partial,'wb') as f: f.truncate(size)
    # MBR partitions: FAT32 LBA 0x0c and Linux 0x83; start sector 2048.
    mbr=bytearray(512)
    def entry(offset,ptype,start,bytesize):
        sectors=bytesize//512
        mbr[offset:offset+16]=bytes([0,0xfe,0xff,0xff,ptype,0xfe,0xff,0xff])+struct.pack('<II',start//512,sectors)
    entry(446,0x0c,boot_start,boot_size); entry(462,0x83,root_start,root_size)
    mbr[510:512]=b'\x55\xaa'
    with open(partial,'r+b') as target:
        target.write(mbr)
        for source,offset in ((boot,boot_start),(ext,root_start)):
            target.seek(offset)
            with open(source,'rb') as inp:
                while chunk:=inp.read(8*mib): target.write(chunk)
    if partial.stat().st_size != size:
        raise SystemExit('Final image size mismatch')
    # Validate actual partition slices, not the pre-assembly files.
    with open(partial,'rb') as disk:
        for source,offset,length in ((boot,boot_start,boot_size),(ext,root_start,root_size)):
            disk.seek(offset)
            with open(source,'rb') as expected:
                remaining=length
                while remaining:
                    count=min(8*mib,remaining)
                    if disk.read(count)!=expected.read(count):
                        raise SystemExit('Final partition content mismatch')
                    remaining-=count
    partial.replace(out)
    print('Image:',out,'bytes:',size,'boot:',boot_size,'root:',root_size)
