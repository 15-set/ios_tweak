import hashlib,io,plistlib,sys,tarfile
from pathlib import Path
base,deb,dylib,panel=map(Path,sys.argv[1:])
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
assert 'Package: com.dao.snowboard' in control and 'Version: 1.5.37-Beta4-king25-paneldiag1' in control
pref=plistlib.loads(new[entry][-1])['entry']; prefix='./Library/PreferenceBundles/'+pref['bundle']+'.bundle/'
info=plistlib.loads(new[prefix+'Info.plist'][-1]);assert pref['detail']==info['NSPrincipalClass']=='KingSnowRoot'
rows=plistlib.loads(new[prefix+'Root.plist'][-1])['items']; keys={x.get('key') for x in rows}
assert {'CustomIconSizeEnabled','CustomIconSize','CustomCornerRadiusEnabled','CustomCornerRadius'}<=keys
assert all(x.get('defaults')=='com.spark.snowboardprefs' for x in rows if x.get('key'))
assert new[prefix+'KingSnowPrefs.roothidepatch'][-1]=='/usr/lib/DynamicPatches/AutoPatches.dylib'
assert new[prefix+'KingSnowPrefs'][:3]==(0,0,0o755) and new[prefix+'KingSnowPrefs'][-1]==panel.read_bytes()
assert b'SFRPREF %s' in panel.read_bytes() and b'specifiers loaded count=' in panel.read_bytes()
lib='./Library/MobileSubstrate/DynamicLibraries/SBFolderRound'
assert plistlib.loads(new[lib+'.plist'][-1])['Filter']['Bundles']==['com.apple.springboard']
assert new[lib+'.dylib'][:3]==(0,0,0o755) and new[lib+'.dylib'][-1]==dylib.read_bytes()
assert b'SFR KING25 START' in dylib.read_bytes() and b'SFR25 frame event=' in dylib.read_bytes() and b'com.dao.sfr23.closeMatch' in dylib.read_bytes()
assert len(changed)==1
print('archive/base preservation, owner/mode, RootHide link, preference class, four settings keys, SpringBoard-only filter: PASS')
print('version=1.5.37-Beta4-king25-paneldiag1 bytes=',deb.stat().st_size,'sha256=',hashlib.sha256(deb.read_bytes()).hexdigest())
