// Module vidéo natif de la Régie Cassissium (Mac).
// Lit le film d'origine (ProRes 10 bits…) avec AVFoundation, le moteur de QuickTime, et l'affiche en plein
// écran sur l'écran du vidéoprojecteur, sans copie ni conversion : décodage Apple, images 10 bits jusqu'à
// l'affichage, aucune mise à l'échelle si l'écran a la taille du film, aucun mélange d'images.
//
// Deux façons de le lancer :
//  - par la régie : `CassissiumVideo --regie` ; ordres et événements en JSON, une ligne par message,
//    sur l'entrée et la sortie standard (voir la liste des ordres plus bas) ;
//  - seul (double-clic sur « Cassissium Essai 10 bits ») : choix d'un film, lecture plein écran sur le
//    second écran (ou l'écran principal), Espace = pause, Échap = quitter, bilan à la fin.

import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import UniformTypeIdentifiers

setvbuf(stdout, nil, _IOLBF, 0)

func envoyer(_ d: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: d),
          let s = String(data: data, encoding: .utf8) else { return }
    FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!)
}

final class FenetreFilm: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

func idEcran(_ e: NSScreen) -> CGDirectDisplayID {
    (e.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
}

func ecranVideoprojecteur(id: UInt32?) -> NSScreen {
    if let id = id, let e = NSScreen.screens.first(where: { idEcran($0) == id }) { return e }
    let principal = CGMainDisplayID()
    return NSScreen.screens.first(where: { idEcran($0) != principal }) ?? NSScreen.main ?? NSScreen.screens[0]
}

func codeFourCC(_ c: FourCharCode) -> String {
    let b = [UInt8((c >> 24) & 255), UInt8((c >> 16) & 255), UInt8((c >> 8) & 255), UInt8(c & 255)]
    return String(bytes: b, encoding: .ascii) ?? "?"
}

final class Lecteur: NSObject {
    let fenetre: FenetreFilm
    let vue = NSView()
    let calque = AVPlayerLayer()
    let player = AVPlayer()
    var ecran: NSScreen
    var observateurTemps: Any?
    var observateurEtat: NSKeyValueObservation?
    var surPret: ((AVPlayerItem) -> Void)?
    var surFin: (() -> Void)?

    init(ecran: NSScreen) {
        self.ecran = ecran
        fenetre = FenetreFilm(contentRect: ecran.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        fenetre.backgroundColor = .black
        fenetre.isOpaque = true
        fenetre.hasShadow = false
        fenetre.level = .screenSaver
        fenetre.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        fenetre.isReleasedWhenClosed = false
        vue.wantsLayer = true
        vue.layer?.backgroundColor = NSColor.black.cgColor
        calque.player = player
        calque.videoGravity = .resizeAspect
        calque.backgroundColor = NSColor.black.cgColor
        // Images décodées gardées en 10 bits 4:2:2 (format du ProRes 422) jusqu'à l'affichage.
        calque.pixelBufferAttributes = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange]
        calque.frame = vue.bounds
        calque.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        calque.contentsScale = ecran.backingScaleFactor
        vue.layer?.addSublayer(calque)
        fenetre.contentView = vue
        player.automaticallyWaitsToMinimizeStalling = false
        player.preventsDisplaySleepDuringVideoPlayback = true
        observateurTemps = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in
            guard let self = self, self.player.rate != 0, t.isNumeric else { return }
            envoyer(["ev": "temps", "t": t.seconds])
        }
        NotificationCenter.default.addObserver(self, selector: #selector(finDuFilm(_:)), name: .AVPlayerItemDidPlayToEndTime, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(echec(_:)), name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
    }

    func placer(sur e: NSScreen) {
        ecran = e
        fenetre.setFrame(e.frame, display: true)
        calque.contentsScale = e.backingScaleFactor
    }

    func montrer() { fenetre.orderFrontRegardless() }
    func cacher() { fenetre.orderOut(nil) }

    func charger(_ chemin: String, son: Bool) {
        let url = URL(fileURLWithPath: chemin)
        guard FileManager.default.fileExists(atPath: chemin) else {
            envoyer(["ev": "erreur", "message": "fichier introuvable : \(chemin)"]); return
        }
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        player.isMuted = !son
        observateurEtat = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if it.status == .readyToPlay {
                    self.surPret?(it)
                    self.annoncerPret(it)
                } else if it.status == .failed {
                    envoyer(["ev": "erreur", "message": it.error?.localizedDescription ?? "lecture impossible"])
                }
            }
        }
        player.replaceCurrentItem(with: item)
    }

    func annoncerPret(_ it: AVPlayerItem) {
        var infos: [String: Any] = ["ev": "pret", "duree": it.duration.isNumeric ? it.duration.seconds : 0]
        if let piste = it.asset.tracks(withMediaType: .video).first {
            infos["ips"] = Double(piste.nominalFrameRate)
            infos["largeur"] = Double(piste.naturalSize.width)
            infos["hauteur"] = Double(piste.naturalSize.height)
            if let f = piste.formatDescriptions.first {
                let fd = f as! CMFormatDescription
                infos["codec"] = codeFourCC(CMFormatDescriptionGetMediaSubType(fd))
                if let ext = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_Depth) as? NSNumber {
                    infos["profondeur"] = ext.intValue
                }
            }
        }
        infos["ecran"] = ecran.localizedName
        infos["ecranBits"] = NSBitsPerPixelFromDepth(ecran.depth)
        infos["ecranHz"] = Double(ecran.maximumFramesPerSecond)
        envoyer(infos)
    }

    func lire() {
        guard player.currentItem != nil else { return }
        player.play()
    }

    func bilan() -> [String: Any] {
        guard let ev = player.currentItem?.accessLog()?.events.last else { return ["ev": "qualite", "images": 0, "perdues": 0] }
        let perdues = max(0, ev.numberOfDroppedVideoFrames)
        let duree = ev.durationWatched
        let ips = Double(player.currentItem?.asset.tracks(withMediaType: .video).first?.nominalFrameRate ?? 0)
        return ["ev": "qualite", "images": Int((duree * ips).rounded()), "perdues": perdues]
    }

    func arreter() {
        envoyer(bilan())
        player.pause()
        player.replaceCurrentItem(with: nil)
        observateurEtat = nil
    }

    @objc func finDuFilm(_ n: Notification) {
        guard (n.object as? AVPlayerItem) === player.currentItem else { return }
        envoyer(bilan())
        envoyer(["ev": "fin"])
        surFin?()
    }

    @objc func echec(_ n: Notification) {
        let e = (n.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription ?? "lecture interrompue"
        envoyer(["ev": "erreur", "message": e])
    }
}

// Fréquence de l'écran (ex. 50 Hz pour un film à 25 images/s) : même résolution, autre fréquence.
func changerFrequence(ecran: NSScreen, hz: Double) -> [String: Any] {
    let id = idEcran(ecran)
    guard let actuel = CGDisplayCopyDisplayMode(id) else { return ["ev": "frequence", "ok": false, "message": "mode actuel inconnu"] }
    let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
    let modes = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
    let candidats = modes.filter { $0.pixelWidth == actuel.pixelWidth && $0.pixelHeight == actuel.pixelHeight && $0.width == actuel.width && abs($0.refreshRate - hz) < 0.6 }
    guard let mode = candidats.first else {
        let dispo = Set(modes.filter { $0.pixelWidth == actuel.pixelWidth && $0.pixelHeight == actuel.pixelHeight }.map { $0.refreshRate }).sorted()
        return ["ev": "frequence", "ok": false, "actuel": actuel.refreshRate, "disponibles": dispo, "message": "\(hz) Hz non proposé par cet écran"]
    }
    if abs(actuel.refreshRate - hz) < 0.6 { return ["ev": "frequence", "ok": true, "actuel": actuel.refreshRate] }
    let err = CGDisplaySetDisplayMode(id, mode, nil)
    return ["ev": "frequence", "ok": err == .success, "actuel": CGDisplayCopyDisplayMode(id)?.refreshRate ?? 0, "code": Int(err.rawValue)]
}

let app = NSApplication.shared
let modeRegie = CommandLine.arguments.contains("--regie")
var lecteur: Lecteur!

if modeRegie {
    // ----- Piloté par la régie -----
    // Ordres : {"cmd":"ecran","id":<id d'écran>} · {"cmd":"charger","fichier":"…","son":false} · {"cmd":"montrer"}
    // {"cmd":"cacher"} · {"cmd":"lecture"} · {"cmd":"pause"} · {"cmd":"aller","t":12.5} · {"cmd":"stop"}
    // {"cmd":"frequence","hz":50} · {"cmd":"etat"} · {"cmd":"quitter"}
    // Événements : pret, temps, fin, qualite, erreur, frequence, etat.
    app.setActivationPolicy(.accessory)
    lecteur = Lecteur(ecran: ecranVideoprojecteur(id: nil))
    var reste = Data()
    FileHandle.standardInput.readabilityHandler = { h in
        let d = h.availableData
        if d.isEmpty { DispatchQueue.main.async { exit(0) } ; return }   // la régie s'est fermée
        reste.append(d)
        while let i = reste.firstIndex(of: 10) {
            let ligne = reste.subdata(in: reste.startIndex..<i)
            reste.removeSubrange(reste.startIndex...i)
            guard let o = try? JSONSerialization.jsonObject(with: ligne) as? [String: Any], let cmd = o["cmd"] as? String else { continue }
            DispatchQueue.main.async {
                switch cmd {
                case "ecran":
                    lecteur.placer(sur: ecranVideoprojecteur(id: (o["id"] as? NSNumber)?.uint32Value))
                case "charger":
                    lecteur.charger(o["fichier"] as? String ?? "", son: o["son"] as? Bool ?? false)
                case "montrer": lecteur.montrer()
                case "cacher": lecteur.cacher()
                case "lecture": lecteur.lire()
                case "pause": lecteur.player.pause()
                case "aller":
                    let t = CMTime(seconds: (o["t"] as? NSNumber)?.doubleValue ?? 0, preferredTimescale: 600)
                    lecteur.player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
                case "stop": lecteur.arreter()
                case "frequence": envoyer(changerFrequence(ecran: lecteur.ecran, hz: (o["hz"] as? NSNumber)?.doubleValue ?? 50))
                case "etat":
                    envoyer(["ev": "etat", "t": lecteur.player.currentTime().seconds, "vitesse": lecteur.player.rate,
                             "ecran": lecteur.ecran.localizedName, "ecrans": NSScreen.screens.map { ["id": idEcran($0), "nom": $0.localizedName] }])
                case "quitter": exit(0)
                default: envoyer(["ev": "erreur", "message": "ordre inconnu : \(cmd)"])
                }
            }
        }
    }
    envoyer(["ev": "demarre", "version": "1.0"])
} else {
    // ----- Appli d'essai : comparer avec QuickTime -----
    app.setActivationPolicy(.regular)
    app.activate(ignoringOtherApps: true)
    let panneau = NSOpenPanel()
    panneau.title = "Film à lire (ProRes, H.264…)"
    panneau.allowedContentTypes = [.movie, .quickTimeMovie, .mpeg4Movie]
    panneau.allowsMultipleSelection = false
    guard panneau.runModal() == .OK, let url = panneau.url else { exit(0) }
    lecteur = Lecteur(ecran: ecranVideoprojecteur(id: nil))
    var debut = Date()
    func terminer() {
        let b = lecteur.bilan()
        lecteur.player.pause()
        lecteur.cacher()
        NSCursor.unhide()
        let alerte = NSAlert()
        alerte.messageText = "Lecture terminée"
        alerte.informativeText = "Images lues : environ \(b["images"] ?? 0)\nImages perdues : \(b["perdues"] ?? 0)\nDurée : \(Int(Date().timeIntervalSince(debut))) s\nÉcran : \(lecteur.ecran.localizedName), \(lecteur.ecran.maximumFramesPerSecond) Hz"
        alerte.runModal()
        exit(0)
    }
    lecteur.surPret = { _ in
        lecteur.montrer()
        lecteur.fenetre.makeKeyAndOrderFront(nil)
        NSCursor.hide()
        debut = Date()
        lecteur.lire()
    }
    lecteur.surFin = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { terminer() } }
    lecteur.charger(url.path, son: true)
    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
        if e.keyCode == 53 { terminer() }                       // Échap
        if e.keyCode == 49 { if lecteur.player.rate == 0 { lecteur.lire() } else { lecteur.player.pause() } }  // Espace
        return nil
    }
}

app.run()
