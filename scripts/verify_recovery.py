from pathlib import Path
# Run after swift test on an Apple Silicon Mac with screen capture permission.
# Actual ScreenCaptureKit, isolated local journal and loopback HTTP/WS/DDP only.
import time, base64, hashlib
import http.server, socket, threading, json, tempfile, subprocess
program=r'''
import Foundation
@testable import HyperionCore
@main struct BootCheck {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        var config = AppConfig()
        config.instances[0].wled.host = "127.0.0.1"
        config.instances[0].wled.httpPort = UInt16(args[1])!
        config.instances[0].wled.ddpPort = UInt16(args[2])!
        let checkPower = ["login", "keepOn", "restoreOn"].contains(args[4])
        if args[4] == "keepOn" { config.powerPolicy.onStop = .keepOn }
        if args[4] == "restoreOn" { config.powerPolicy.onStop = .restorePreviousPower }
        let store = try WLEDRecoveryStore(directory: URL(fileURLWithPath: args[3]))
        let offline = ["cancel","return"].contains(args[4])
        if offline { config.instances[0].capture.displayUUID = UUID() }
        if args[4] == "isolated" {
            var peer = LEDInstanceConfig()
            peer.wled.host = "127.0.0.1"
            peer.wled.httpPort = 1
            peer.wled.ddpPort = 2
            config.instances.append(peer)
        }
        if args[4] == "automatic" {
            var policy = SourcePolicy()
            policy.manualSeconds = 1
            config.instances[0].wled.policy = policy
        }
        let controller = AppController(config: config, recoveryStore: store)
        controller.handleAppLaunched()
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if controller.isCapturing || controller.displayWaitMessage != nil || !controller.captureRequested { break }
        }
        print("phase",args[4],"available",controller.displays.map { $0.id },"saved",config.instances[0].capture.displayID ?? 0,
              "capturing",controller.isCapturing,"waiting",controller.displayWaitMessage != nil,"error",controller.globalError ?? "none")
        guard controller.isCapturing == !offline, (controller.displayWaitMessage != nil) == offline else { exit(2) }
        if args[4] == "return" {
            controller.config.instances[0].capture.selectDisplay(nil)
            for _ in 0..<50 {
                try await Task.sleep(nanoseconds: 100_000_000)
                if controller.isCapturing { break }
            }
            print("resumed",controller.isCapturing)
            guard controller.isCapturing else { exit(3) }
        }
        let id = config.instances[0].id
        if args[4] == "external" {
            try await Task.sleep(nanoseconds: 1_900_000_000)
            guard controller.state(for: id).socketConnected, controller.activeSource(for: id) == .external else { exit(12) }
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
        if args[4] == "isolated" {
            try await Task.sleep(nanoseconds: 4_000_000_000)
            print("isolated",controller.isCapturing, controller.activeStreamCount,store.records.count,controller.state(for: id).stage,controller.state(for: id).lastError ?? "ok")
            guard controller.isCapturing, controller.activeStreamCount == 1, store.records.count == 1 else { exit(16) }
        }
        if args[4] == "wake" {
            await controller.handlePowerEvent(.lock(true))
            await controller.handlePowerEvent(.systemSleep(true))
            await controller.handlePowerEvent(.systemSleep(false))
            try await Task.sleep(nanoseconds: 1_500_000_000)
            guard !controller.isCapturing, controller.isWaitingForResume else { exit(17) }
            await controller.handlePowerEvent(.lock(false))
            try await Task.sleep(nanoseconds: 3_000_000_000)
            guard controller.isCapturing, !controller.isWaitingForResume else { exit(18) }
        }
        if args[4] == "automatic" {
            await controller.triggerWLEDEffect(id: id, effectID: 4)
            guard controller.activeSource(for: id) == .manual else { exit(19) }
            try await Task.sleep(nanoseconds: 8_000_000_000)
            guard controller.activeSource(for: id) == .screen else { exit(20) }
        }
        if args[4] == "manual" {
            await controller.triggerWLEDEffect(id: id, effectID: 3)
            guard controller.activeSource(for: id) == .manual else { exit(13) }
            try await Task.sleep(nanoseconds: 1_300_000_000)
            await controller.resumeLiveStream(id: id)
            guard controller.activeSource(for: id) == .screen else { exit(14) }
        }
        if ["reboot","loss"].contains(args[4]) {
            try await Task.sleep(nanoseconds: 14_000_000_000)
            print("after recovery",controller.state(for: id).stage)
            guard controller.isCapturing, controller.activeSource(for: id) == .screen else { exit(15) }
        }
        if args[4] == "cycles" {
            for _ in 0..<50 {
                await controller.stopCapture()
                guard store.records.isEmpty else { exit(10) }
                await controller.startCapture()
                guard controller.isCapturing else { exit(11) }
            }
        }
        if checkPower {
            await controller.refreshDeviceInfo(for: id)
            guard let info = controller.state(for: id).wledInfo, info.isOn && info.isLiveActive else { exit(21) }
        }
        await controller.stopCapture()
        if checkPower {
            let info = controller.state(for: id).wledInfo
            guard info?.isOn == (args[4] != "login"), info?.isLiveActive == false, info?.liveSource == nil else { exit(22) }
        }
        try await Task.sleep(nanoseconds: 1_400_000_000)
        guard !controller.captureRequested && !controller.isCapturing && controller.displayWaitMessage == nil && store.records.isEmpty else { exit(5) }
    }
}
'''
with tempfile.TemporaryDirectory() as folder, socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as udp:
 temp=Path(folder)
 (temp/'boot.swift').write_text(program)
 lib='.build/out/Products/Debug'
 subprocess.run(['swiftc','-parse-as-library','-target','arm64-apple-macosx14.0','-I',lib,'-L',lib,'-lHyperionCore',temp/'boot.swift','-o',temp/'BootCheck'],check=True)
 udp.bind(('127.0.0.1',0))
 events=[]
 state=dict(on=False,lor=0,udpn=dict(send=False,recv=True,rgrp=1),seg=[dict(id=0,start=0,stop=120)])
 info=dict(live=False,lm='DDP',lip='127.0.0.1',mac='011223344556',leds=dict(count=120,rgbw=False))
 def receive():
  while True:
   try:data=udp.recv(1510)
   except socket.timeout:
    if finished.is_set(): return
    continue
   except OSError:return
   if len(data)==370 and data[2]==11:
    last[0] = time.monotonic()
    events.append('DDP')
    info['live']=True
 last=[0.0]
 finished=threading.Event()
 udp.settimeout(0.25)
 receiver=threading.Thread(target=receive,daemon=True)
 receiver.start()
 class Device(http.server.BaseHTTPRequestHandler):
  protocol_version='HTTP/1.1'
  def log_message(self,*args):pass
  def reply(self,payload):
   body=json.dumps(payload).encode()
   self.send_response(200)
   self.send_header("Content-Length",str(len(body)))
   self.send_header("Content-Type","application/json")
   self.end_headers()
   self.wfile.write(body)
  def do_GET(self):
   if self.path=='/ws':
    if mode!='external':
     self.send_error(404)
     return
    key=self.headers['Sec-WebSocket-Key']+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
    self.send_response(101)
    self.send_header('Upgrade','websocket')
    self.send_header('Connection','Upgrade')
    self.send_header('Sec-WebSocket-Accept',base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
    self.end_headers()
    time.sleep(0.45)
    for update in [dict(bri=74),dict(on=False)]:
     state.update(update)
     event=json.dumps(dict(state=update)).encode()
     self.wfile.write(bytes([0x81,len(event)])+event)
     time.sleep(0.45)
    time.sleep(2.5)
    self.close_connection=True
    return
   if time.monotonic()-last[0]>1:info['live']=False
   if mode=='reboot' and 'on' in events and time.monotonic()-start > 1 and 'reboot' not in events:
    events.append('reboot')
    info['uptime']=0
    state['on']=False
   if mode=='loss' and 'on' in events and 1<time.monotonic()-start<8:
    events.append('loss')
    self.send_error(503)
    return
   info['uptime']=int(time.monotonic()-start)+(0 if 'reboot' in events else 200)
   if mode == "late" and events.count('offline') < 2:
    events.append('offline')
    self.send_error(503)
    return
   events.append('GET')
   self.reply(dict(state=state,info=info))
  def do_POST(self):
   patch=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
   events.append(('on' if patch['on'] else 'off') if 'on' in patch else 'prepare')
   if 'lor' in patch:state['lor']=patch['lor']
   if 'seg' in patch:state['seg'][0].update(patch['seg'][0])
   if 'on' in patch:state['on']=patch['on']
   if 'live' in patch:info['live']=patch['live']
   if 'udpn' in patch:
    state['udpn']['rgrp']=patch['udpn'].get('rgrp',1)
    state['udpn']['recv']=bool(state['udpn']['rgrp'])
   self.reply({'success':True})
 with http.server.ThreadingHTTPServer(('127.0.0.1',0),Device) as srv:
  threading.Thread(target=srv.serve_forever,daemon=True).start()
  for mode in ['login','keepOn','restoreOn','cancel','return','late','external','manual','automatic','wake','isolated','reboot','loss','cycles']:
   events.clear()
   start=time.monotonic()
   state.update(on=mode=='restoreOn',lor=0,bri=100)
   info.update(live=False,uptime=200)
   result=subprocess.run([temp/'BootCheck',str(srv.server_port),str(udp.getsockname()[1]),temp/'state',mode],timeout=200)
   print(mode,events[:14],result.returncode,flush=True)
   assert result.returncode==0
   if mode in ['reboot','loss']:assert events.count('prepare')>=2 and events.count('off')==1
   if mode=='isolated':assert events.count('on')==1 and events.count('off')==1 and events.count('prepare')==1
   if mode=='wake':assert events.count('on')==2 and events.count('off')==2
   if mode=='cycles':assert events.count('off')==51
   if mode=='external':assert state['udpn']['rgrp']==1 and events.count('on')==1 and not state['on'] and state['bri']==74 and 'off' not in events
   elif mode in ['keepOn','restoreOn']:
    assert state['on'] and not info['live'] and 'off' not in events and state['udpn']['rgrp']==1
   elif mode=='cancel':assert not events
   else:assert events.index('DDP')<events.index('on')<events.index('off') and state['udpn']['rgrp']==1

  srv.shutdown()
  finished.set()
  receiver.join(timeout=1)
