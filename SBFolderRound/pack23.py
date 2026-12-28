import sys, io, tarfile, plistlib, hashlib
from pathlib import Path
base, tweak, panel, out=map(Path,sys.argv[1:])
b=base.read_bytes();assert hashlib.sha256(b).hexdigest()=='54a62ce3b937caec5eecc4ae9046a463f777558ee0af39ed4f71a5c15e136320'
pos=8; arch={}
while pos<len(b):
    h=b[pos:pos+60]; n=int(h[48:58]); arch[h[:16].decode().strip().rstrip('/')]=b[pos+60:pos+60+n];pos+=60+n+(n&1)
pl=plistlib.dumps
old='./Library/PreferenceBundles/SnowboardPrefs.bundle/'
new='./Library/PreferenceBundles/KingSnowPrefs.bundle/'
entry='./Library/PreferenceLoader/Preferences/SnowboardPrefs.plist'
lib='./Library/MobileSubstrate/DynamicLibraries/SBFolderRound'
for name in ['control.tar.xz','data.tar.xz']:
    buf=io.BytesIO()
    with tarfile.open(fileobj=io.BytesIO(arch[name]),mode='r:xz') as src, tarfile.open(fileobj=buf,mode='w:xz',format=tarfile.GNU_FORMAT,preset=3) as dst:
        def add(path,data=None,mode=0o644):
            info=tarfile.TarInfo(path); info.uname='root';info.gname='wheel';info.mode=mode
            if data is None: info.type=tarfile.DIRTYPE
            else: info.size=len(data)
            dst.addfile(info,io.BytesIO(data) if data else None)
        def addlink(path,target):
            info=tarfile.TarInfo(path); info.type=tarfile.SYMTYPE; info.linkname=target; info.uname='root'; info.gname='wheel'; info.mode=0o777; dst.addfile(info)
        for item in src.getmembers():
            data=src.extractfile(item).read() if item.isfile() else None
            if item.name in ('./control','control'):
                lines=[]
                for line in data.decode().splitlines():
                    if line.startswith('Version:'): line='Version: 1.5.37-Beta4-king25-paneldiag1'
                    if line.startswith(('Conflicts:','Replaces:')): line+=', com.king.sbfolderround'
                    if line.startswith('Description:'): line='Description: SnowBoard RootHide · 文件夹关闭尺寸匹配与独立设置页'
                    lines.append(line)
                data=('\n'.join(lines)+'\n').encode()
            if item.name==entry:
                d=plistlib.loads(data); d['entry'].update(bundle='KingSnowPrefs',detail='KingSnowRoot',icon='icon.png'); data=pl(d)
            if data is not None:item.size=len(data)
            dst.addfile(item,io.BytesIO(data) if data is not None else None)
        if name=='data.tar.xz':
            add(lib+'.dylib',tweak.read_bytes(),0o755)
            add(lib+'.plist',Path('SBFolderRound/SBFolderRound.plist').read_bytes())
            add(new,mode=0o755)
            add(new+'KingSnowPrefs',panel.read_bytes(),0o755)
            addlink(new+'KingSnowPrefs.roothidepatch','/usr/lib/DynamicPatches/AutoPatches.dylib')
            add(new+'Info.plist',pl(dict(CFBundleExecutable='KingSnowPrefs',CFBundleIdentifier='com.dao.kingsnowprefs',CFBundleName='KingSnowPrefs',CFBundleVersion='25',CFBundlePackageType='BNDL',NSPrincipalClass='KingSnowRoot')))
            for i in ['icon.png','icon@2x.png','icon@3x.png']:add(new+i,src.extractfile(old+i).read())
            options={d['key']:d for d in plistlib.loads(src.extractfile(old+'IconOptions.plist').read())['items'] if 'key' in d}
            rows=[dict(cell='PSGroupCell',label='SnowBoard  ·  king25'),dict(cell='PSButtonCell',label='原版主题与完整设置',action='openOriginal')]
            for key,label in [('CustomIconSizeEnabled','自定义图标大小'),('CustomIconSize',''),('CustomIconSizeBadgesEnabled','同步缩放角标'),('CustomCornerRadiusEnabled','自定义圆角'),('CustomCornerRadius','')]:
                r=options[key]; r['PostNotification']='com.spark.snowboard.refresh'
                if label:r['label']=label
                rows.append(r)
            rows.extend([dict(cell='PSGroupCell',footerText='默认大小为 1。若刷新后未生效，请重新载入桌面。'),dict(cell='PSButtonCell',action='refreshSnow',label='刷新图标')])
            add(new+'Root.plist',pl(dict(items=rows,title='SnowBoard')))
    arch[name]=buf.getvalue()
with out.open('wb') as f:
    f.write(b'!<arch>\n')
    for key in ('debian-binary','control.tar.xz','data.tar.xz'):
        val=arch[key];f.write(f'{key:<16}{0:<12}{0:<6}{0:<6}{100644:<8}{len(val):<10}`\n'.encode()+val+b'\n'*(len(val)%2))
print(out,out.stat().st_size)
