#!/usr/bin/env python3
"""Does not access external sites: test transport using the Xray blackhole HTTP response.
Run with PYTHONPATH=. XRAY_TEST_BIN=/path/to/xray python3 tests/test_xray_smoke.py
"""
import json,os,subprocess,tempfile,time,uuid
from pathlib import Path
from http.server import HTTPServer,BaseHTTPRequestHandler
import threading
import xray_manager as m
class Handler(BaseHTTPRequestHandler):
 def do_GET(self):
  self.send_response(200); self.end_headers(); self.wfile.write(b'XHTTP-OK')
 def log_message(self,*a): pass
core=Path(os.environ['XRAY_TEST_BIN']).resolve()
with tempfile.TemporaryDirectory() as d:
 n=Path(d)
 subprocess.run(['openssl','req','-x509','-newkey','rsa:2048','-nodes','-keyout',str(n/'key.pem'),'-out',str(n/'cert.pem'),'-days','2','-subj','/CN=example.com','-addext','subjectAltName=DNS:example.com'],check=True,capture_output=True)
 http=HTTPServer(('127.0.0.1',0),Handler); threading.Thread(target=http.serve_forever,daemon=True).start()
 for mode in ('tls-h3','argo-h2'):
  port=m.free_port(udp=mode=='tls-h3',loopback=True)
  cport=m.free_port(loopback=True)
  server,out,_=m.config_pair(mode,'127.0.0.1',port,str(uuid.uuid4()),'/test',n,'example.com')
  server['inbounds'][0]['listen']='127.0.0.1'
  server['outbounds']=[{'protocol':'blackhole','settings':{'response':{'type':'http'}}}]
  if mode=='tls-h3':
   out['streamSettings']['tlsSettings']['pinnedPeerCertSha256']=subprocess.check_output(['openssl','x509','-in',str(n/'cert.pem'),'-noout','-fingerprint','-sha256'],text=True).split('=')[1].strip()
  if mode=='argo-h2':
   # Test backend without Cloudflare: local HTTP/1.1 origin.
   out['settings']['vnext'][0]['port']=port
   out['streamSettings']['security']='none';out['streamSettings'].pop('tlsSettings')
  client={'log':{'loglevel':'warning'},'inbounds':[{'listen':'127.0.0.1','port':cport,'protocol':'socks','settings':{'auth':'noauth'}}],'outbounds':[out]}
  env=os.environ.copy();env['SSL_CERT_FILE']=str(n/'cert.pem')
  procs=[]
  try:
   for name,conf in [('server',server),('client',client)]:
    f=n/(name+'.json');f.write_text(json.dumps(conf))
    procs.append(subprocess.Popen([str(core),'run','-config',str(f)],env=env,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL))
   time.sleep(1)
   assert all(p.poll() is None for p in procs)
   r=subprocess.run(['curl','-sS','-o','/dev/null','-w','%{http_code}','--noproxy','','--proxy',f'socks5h://127.0.0.1:{cport}','--max-time','8',f'http://127.0.0.1:{http.server_port}/'],capture_output=True,text=True)
   assert r.returncode==0 and r.stdout=='403',(mode,r.stderr,r.stdout)
   print('PASS local bidirectional transport (HTTP 403 blackhole response)',mode)
  finally:
   for p in procs:p.terminate()
   for p in procs:p.wait(timeout=5)
 http.shutdown()
