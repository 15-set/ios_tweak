import io,tarfile,lzma,pathlib,sys,time
root=pathlib.Path('package')
def tarbytes(base,exclude=()):
 out=io.BytesIO()
 with tarfile.open(fileobj=out,mode='w',format=tarfile.GNU_FORMAT) as t:
  for p in sorted(base.rglob('*')):
   if any(x in p.relative_to(base).parts for x in exclude):continue
   ti=t.gettarinfo(str(p),'./'+p.relative_to(base).as_posix()); ti.uid=ti.gid=0;ti.uname=ti.gname='root'
   if p.is_file():
    with p.open('rb') as f:t.addfile(ti,f)
   else:t.addfile(ti)
 return lzma.compress(out.getvalue())
if sys.argv[1]=='unpack':
 b=pathlib.Path('original.deb').read_bytes();assert b[:8]==b'!<arch>\n';i=8
 while i<len(b):
  h=b[i:i+60];size=int(h[48:58]);name=h[:16].decode().strip().rstrip('/');d=b[i+60:i+60+size];i+=60+size+(size%2)
  if name.startswith(('control.tar','data.tar')):
   dest=root/'DEBIAN' if name.startswith('control') else root;dest.mkdir(parents=True,exist_ok=True)
   with tarfile.open(fileobj=io.BytesIO(d),mode='r:*') as t:t.extractall(dest,filter='fully_trusted')
else:
 out=bytearray(b'!<arch>\n')
 for name,d in [('debian-binary',b'2.0\n'),('control.tar.xz',tarbytes(root/'DEBIAN')),('data.tar.xz',tarbytes(root,('DEBIAN',)))]:
  out+=f'{name+"/":<16}{int(time.time()):<12}{0:<6}{0:<6}{"100644":<8}{len(d):<10}`\n'.encode()+d
  if len(d)%2:out+=b'\n'
 pathlib.Path('dist').mkdir(exist_ok=True);pathlib.Path('dist/com.tsangbaby.merrychristmas_0.6.0+musicfix1_iphoneos-arm64e.deb').write_bytes(out)
