import hashlib,io,plistlib,struct,sys,tarfile
from pathlib import Path
base,deb,dylib,panel=map(Path,sys.argv[1:])
def mach_slices(blob):
 assert blob[:4]==b'\xca\xfe\xba\xbe'
 count=struct.unpack_from('>I',blob,4)[0]; out={}
 for i in range(count):
  cpu,sub,off,size,align=struct.unpack_from('>IIIII',blob,8+20*i)
  thin=blob[off:off+size]; assert struct.unpack_from('<I',thin,0)[0]==0xfeedfacf
  cmds=struct.unpack_from('<I',thin,16)[0]; p=32; lc=[]
  for _ in range(cmds):
   cmd,n=struct.unpack_from('<II',thin,p); lc.append(cmd); p+=n
  out[(cpu,sub)]=(thin,lc)
 return out
def ar(path):
 b=path.read_bytes();assert b.startswith(b'!<arch>\n');p=8;r={}
 while p<len(b):
  h=b[p:p+60];assert h[58:60]==b'`\n';n=int(h[48:58]);r[h[:16].decode().strip().rstrip('/')]=b[p+60:p+60+n];p+=60+n+(n&1)
 return r
def data(path):
 a=ar(path);assert {'debian-binary','control.tar.xz','data.tar.xz'}<=a.keys()
 t=tarfile.open(fileobj=io.BytesIO(a['data.tar.xz']),mode='r:xz');r={}
 for x in t:
  r[x.name]=(x.uid,x.gid,x.mode,t.extractfile(x).read() if x.isfile() else x.linkname)
 return a,r
ba,old= data(base); da,new=data(deb)
entry='./Library/PreferenceLoader/Preferences/SnowboardPrefs.plist'
changed=[k for k in old if k not in new or old[k]!=new[k]]
assert changed==[entry],changed
assert da['control.tar.xz']
control=tarfile.open(fileobj=io.BytesIO(da['control.tar.xz']),mode='r:xz').extractfile('./control').read().decode()
assert 'Package: com.dao.snowboard' in control and 'Version: 1.5.37-Beta4-king27-radius' in control
pref=plistlib.loads(new[entry][-1])['entry']; prefix='./Library/PreferenceBundles/'+pref['bundle']+'.bundle/'
info=plistlib.loads(new[prefix+'Info.plist'][-1]);assert pref['detail']==info['NSPrincipalClass']=='KingSnowRoot'
rows=plistlib.loads(new[prefix+'Root.plist'][-1])['items']; keys={x.get('key') for x in rows}
assert {'CustomIconSizeEnabled','CustomIconSize','CustomCornerRadiusEnabled','CustomCornerRadius'}<=keys
assert all(x.get('defaults')=='com.spark.snowboardprefs' for x in rows if x.get('key'))
assert new[prefix+'KingSnowPrefs.roothidepatch'][-1]=='/usr/lib/DynamicPatches/AutoPatches.dylib'
assert new[prefix+'KingSnowPrefs'][:3]==(0,0,0o755) and new[prefix+'KingSnowPrefs'][-1]==panel.read_bytes()
arches=mach_slices(panel.read_bytes())
arm64=next(v for (cpu,sub),v in arches.items() if cpu==0x0100000c and sub&0x00ffffff==0)
arm64e=next(v for (cpu,sub),v in arches.items() if cpu==0x0100000c and sub&0x00ffffff==2)
assert arm64e[0] and 0x80000034 in arm64e[1], 'arm64e panel must use chained fixups'
assert struct.unpack_from('<I',arm64e[0],8)[0]&0x80000000, 'arm64e new ABI capability missing'
assert b'SFRPREF %s' in panel.read_bytes() and b'panelfix3 specifiers loaded count=' in panel.read_bytes()
assert b'panelfix3 appeared specs=' in panel.read_bytes() and b'_kingRows' not in panel.read_bytes()
assert b'PSListController._specifiers' in panel.read_bytes()
assert len(rows)==9 and sum(r['cell']=='PSGroupCell' for r in rows)==2
lib='./Library/MobileSubstrate/DynamicLibraries/SBFolderRound'
assert plistlib.loads(new[lib+'.plist'][-1])['Filter']['Bundles']==['com.apple.springboard']
assert new[lib+'.dylib'][:3]==(0,0,0o755) and new[lib+'.dylib'][-1]==dylib.read_bytes()
assert b'SFR KING27 START' in dylib.read_bytes() and b'SFR25 frame event=' in dylib.read_bytes() and b'com.dao.sfr23.closeMatch' in dylib.read_bytes()
assert len(changed)==1
print('archive/base preservation, owner/mode, RootHide link, preference class, four settings keys, SpringBoard-only filter: PASS')
print('version=1.5.37-Beta4-king27-radius bytes=',deb.stat().st_size,'sha256=',hashlib.sha256(deb.read_bytes()).hexdigest())

assert b'SFR26 close event=' in dylib.read_bytes() and b'com.dao.sfr26.liveMini' in dylib.read_bytes()

assert b'SFR27 prefs' in dylib.read_bytes() and b'SFR27 frame' in dylib.read_bytes()
