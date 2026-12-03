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
import QuartzCore
import UniformTypeIdentifiers

setvbuf(stdout, nil, _IOLBF, 0)

func envoyer(_ d: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: d),
          let s = String(data: data, encoding: .utf8) else { return }
    FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!)
}

// ----- Bureaux (Spaces) -----
// La fenêtre de test de la régie peut être en plein écran sur un autre bureau : la fenêtre du film doit être
// sur le même bureau. macOS n'a pas de fonction publique pour cela ; on utilise celles du gestionnaire de
// fenêtres (privées, chargées à l'exécution : si elles manquent, méthode de secours par activation).
typealias FnConnexion = @convention(c) () -> Int32
typealias FnBureauxFenetres = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
typealias FnAjoutRetrait = @convention(c) (Int32, CFArray, CFArray) -> Void
func symbole<T>(_ noms: [String], _ type: T.Type) -> T? {
    let tout = UnsafeMutableRawPointer(bitPattern: -2)   // RTLD_DEFAULT
    for n in noms { if let p = dlsym(tout, n) { return unsafeBitCast(p, to: type) } }
    return nil
}
let cgsConnexion = symbole(["SLSMainConnectionID", "CGSMainConnectionID"], FnConnexion.self)
let cgsBureaux = symbole(["SLSCopySpacesForWindows", "CGSCopySpacesForWindows"], FnBureauxFenetres.self)
let cgsAjouter = symbole(["SLSAddWindowsToSpaces", "CGSAddWindowsToSpaces"], FnAjoutRetrait.self)
let cgsRetirer = symbole(["SLSRemoveWindowsFromSpaces", "CGSRemoveWindowsFromSpaces"], FnAjoutRetrait.self)

func bureaux(_ fenetre: Int) -> [UInt64] {
    guard fenetre > 0, let c = cgsConnexion, let f = cgsBureaux,
          let r = f(c(), 0x7, [NSNumber(value: fenetre)] as CFArray)?.takeRetainedValue() as? [NSNumber] else { return [] }
    return r.map { $0.uint64Value }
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
    var observateurLecture: NSKeyValueObservation?
    var surPret: ((AVPlayerItem) -> Void)?
    var surFin: (() -> Void)?
    var bilanEnvoye = false
    var tailleReelle = false
    // « ecran » : plein écran sur le vidéoprojecteur, au-dessus de tout, sur tous les bureaux.
    // « fenetre » : posée sur la fenêtre de test de la régie, et seulement sur son bureau.
    var niveau = "ecran"
    var place = false
    var fenetreRegie = 0      // numéro de la fenêtre de test de la régie (pour la suivre de bureau en bureau)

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
        // Pendant le chargement, la fenêtre reste noire : l'image du film n'apparaît qu'au moment où il part.
        calque.opacity = 0
        observateurLecture = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async { if p.timeControlStatus == .playing { self?.voirImage(true) } }
        }
        // Horloge de l'image, 10 fois par seconde, avec l'heure exacte de la mesure (w, en ms) : la régie y cale le son.
        observateurTemps = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] _ in
            guard let self = self, self.player.rate != 0 else { return }
            let t = self.player.currentTime()
            guard t.isNumeric else { return }
            envoyer(["ev": "temps", "t": t.seconds, "w": Date().timeIntervalSince1970 * 1000, "v": Double(self.player.rate)])
        }
        let minuteur = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.surveiller() }
        RunLoop.main.add(minuteur, forMode: .common)
        NotificationCenter.default.addObserver(self, selector: #selector(finDuFilm(_:)), name: .AVPlayerItemDidPlayToEndTime, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(echec(_:)), name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
    }

    func placer(sur e: NSScreen) {
        ecran = e
        fenetre.setFrame(e.frame, display: true)
        calque.contentsScale = e.backingScaleFactor
        ajusterCalque()
    }

    // Zone donnée par la régie, en points, origine en haut à gauche de l'écran principal (repère d'Electron).
    // Met la fenêtre du film sur le bureau de la fenêtre de test de la régie, et seulement sur celui-là.
    // Rend : "deja" (déjà au bon endroit), "ok" (déplacée), "inconnu" (bureau de la régie illisible) ou "echec".
    func rejoindre() -> String {
        let cible = bureaux(fenetreRegie)
        if cible.isEmpty { return "inconnu" }
        let moi = fenetre.windowNumber
        let avant = bureaux(moi)
        if Set(avant) == Set(cible) { return "deja" }
        if let c = cgsConnexion, let ajouter = cgsAjouter, let retirer = cgsRetirer {
            let liste = [NSNumber(value: moi)] as CFArray
            ajouter(c(), liste, cible.map { NSNumber(value: $0) } as CFArray)
            let autres = avant.filter { !cible.contains($0) }
            if !autres.isEmpty { retirer(c(), liste, autres.map { NSNumber(value: $0) } as CFArray) }
            if Set(bureaux(moi)) == Set(cible) { return "ok" }
        }
        return "echec"
    }

    // Fenêtre de test : l'image n'est visible QUE si la fenêtre du film est sur le même bureau que la fenêtre
    // de test. Vérifié 4 fois par seconde : si macOS la déplace (bureau de la régie), elle est aussitôt cachée
    // puis remise à sa place. Jamais d'image sur le bureau de la régie.
    var voulue = false
    var dernierBureau = ""
    func surveiller() {
        guard niveau == "fenetre" else { return }
        var ok = true
        if fenetreRegie > 0 {
            let r = rejoindre()
            ok = r != "echec"
            if r != "deja" && r != dernierBureau { envoyer(["ev": "bureau", "resultat": r]) }
            dernierBureau = r == "deja" ? dernierBureau : r
        }
        let alpha: CGFloat = voulue && ok ? 1 : 0
        if fenetre.alphaValue != alpha { fenetre.alphaValue = alpha }
    }

    func placer(x: Double, y: Double, l: Double, h: Double, id: UInt32?, niveau n: String, devant: Bool) {
        let hauteurPrincipal = NSScreen.screens.first?.frame.height ?? 0
        let r = NSRect(x: x, y: hauteurPrincipal - y - h, width: l, height: h)
        let centre = NSPoint(x: r.midX, y: r.midY)
        ecran = (id.flatMap { i in NSScreen.screens.first(where: { idEcran($0) == i }) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(centre) }) ?? ecran
        niveau = n
        if n == "ecran" {
            fenetre.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            fenetre.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        } else {
            fenetre.level = .floating
            // Pas de « moveToActiveSpace » : la fenêtre ne doit jamais suivre le bureau actif (celui de la régie).
            fenetre.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        }
        fenetre.setFrame(r, display: true)
        calque.contentsScale = ecran.backingScaleFactor
        ajusterCalque()
        if n == "ecran" {
            if voulue { fenetre.alphaValue = 1 }
            fenetre.orderFrontRegardless(); place = true
        } else {
            // Rangée une fois (transparente), puis seulement déplacée de bureau par surveiller().
            if !place { fenetre.alphaValue = 0; fenetre.orderFrontRegardless(); place = true }
            surveiller()
        }
    }

    // Image à 100 % : 1 pixel du film = 1 pixel de l'écran, centrée. Sinon le film remplit la zone.
    func ajusterCalque() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let b = vue.bounds
        let taille = player.currentItem?.presentationSize ?? .zero
        if tailleReelle && taille.width > 0 {
            let f = ecran.backingScaleFactor
            let l = taille.width / f, h = taille.height / f
            let x = (((b.width * f) - taille.width) / 2).rounded() / f
            let y = (((b.height * f) - taille.height) / 2).rounded() / f
            calque.autoresizingMask = []
            calque.frame = NSRect(x: x, y: y, width: l, height: h)
        } else {
            calque.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            calque.frame = b
        }
    }

    // Montrer / cacher par la transparence : la fenêtre reste sur son bureau (fenêtre de test en plein écran).
    func montrer() {
        voulue = true
        if niveau == "ecran" {
            fenetre.alphaValue = 1
            fenetre.orderFrontRegardless(); place = true
        } else {
            if !place { fenetre.alphaValue = 0; fenetre.orderFrontRegardless(); place = true }
            surveiller()
        }
    }
    func cacher() { voulue = false; fenetre.alphaValue = 0 }

    var fondu: Double = 0      // secondes de fondu depuis le noir au départ du film (0 = image nette tout de suite)
    func voirImage(_ oui: Bool) {
        if oui && calque.opacity == 1 { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        calque.removeAllAnimations()
        calque.opacity = oui ? 1 : 0
        if oui && fondu > 0 {
            // Le calque du film passe de transparent (fond noir) à opaque : fondu depuis le noir, puis image intacte.
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 0; a.toValue = 1; a.duration = fondu
            a.timingFunction = CAMediaTimingFunction(name: .linear)
            calque.add(a, forKey: "fondu")
        }
        CATransaction.commit()
    }

    func charger(_ chemin: String, son: Bool) {
        let url = URL(fileURLWithPath: chemin)
        guard FileManager.default.fileExists(atPath: chemin) else {
            envoyer(["ev": "erreur", "message": "fichier introuvable : \(chemin)"]); return
        }
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        bilanEnvoye = false
        voirImage(false)
        player.isMuted = !son
        observateurEtat = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if it.status == .readyToPlay {
                    self.ajusterCalque()
                    // Premières images décodées d'avance : le film part tout de suite à l'ordre de lecture.
                    if self.player.rate == 0 && self.player.currentItem === it { self.player.preroll(atRate: 1, completionHandler: nil) }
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
        infos["ecranBits"] = ecran.depth.bitsPerPixel
        infos["ecranHz"] = Double(ecran.maximumFramesPerSecond)
        envoyer(infos)
    }

    func lire() {
        guard player.currentItem != nil else { return }
        player.play()
    }

    func envoyerBilan() {
        if bilanEnvoye { return }
        bilanEnvoye = true
        envoyer(bilan())
    }

    // Bilan de la lecture : images lues (position atteinte × cadence) et images perdues si macOS les compte
    // (journal d'accès du lecteur ; souvent absent pour un fichier sur le disque : perdues = -1, inconnu).
    func bilan() -> [String: Any] {
        let ips = Double(player.currentItem?.asset.tracks(withMediaType: .video).first?.nominalFrameRate ?? 0)
        let t = player.currentTime().seconds
        let images = t.isFinite && t > 0 ? Int((t * ips).rounded()) : 0
        var perdues = -1
        if let ev = player.currentItem?.accessLog()?.events.last, ev.numberOfDroppedVideoFrames >= 0 { perdues = ev.numberOfDroppedVideoFrames }
        return ["ev": "qualite", "images": images, "perdues": perdues]
    }

    func arreter() {
        if player.currentItem != nil { envoyerBilan() }
        player.pause()
        voirImage(false)
        player.replaceCurrentItem(with: nil)
        observateurEtat = nil
    }

    @objc func finDuFilm(_ n: Notification) {
        guard (n.object as? AVPlayerItem) === player.currentItem else { return }
        envoyerBilan()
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

// ----- Souris retenue hors de l'écran du vidéoprojecteur -----
// Dès qu'elle y entre, elle est remise au bord de l'écran le plus proche (celui de la régie) : jamais visible sur l'image.
var ecranSansSouris: UInt32 = 0
func retenirSouris() {
    guard ecranSansSouris != 0, NSScreen.screens.count > 1,
          let e = NSScreen.screens.first(where: { idEcran($0) == ecranSansSouris }) else { return }
    let p = NSEvent.mouseLocation
    guard e.frame.contains(p) else { return }
    var cible: NSPoint?
    var distance = CGFloat.greatestFiniteMagnitude
    for s in NSScreen.screens where idEcran(s) != ecranSansSouris {
        let f = s.frame
        let q = NSPoint(x: min(max(p.x, f.minX + 1), f.maxX - 2), y: min(max(p.y, f.minY + 2), f.maxY - 1))
        let d = hypot(q.x - p.x, q.y - p.y)
        if d < distance { distance = d; cible = q }
    }
    guard let q = cible, let principal = NSScreen.screens.first else { return }
    // Repère de Quartz : origine en haut à gauche de l'écran principal.
    CGWarpMouseCursorPosition(CGPoint(x: q.x, y: principal.frame.maxY - q.y))
    CGAssociateMouseAndMouseCursorPosition(1)
}
func demarrerVerrouSouris() {
    NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { _ in retenirSouris() }
    NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { e in retenirSouris(); return e }
    let t = Timer(timeInterval: 1.0 / 120, repeats: true) { _ in retenirSouris() }
    RunLoop.main.add(t, forMode: .common)
}

let app = NSApplication.shared
let modeRegie = CommandLine.arguments.contains("--regie")
var lecteur: Lecteur!

if modeRegie {
    // ----- Piloté par la régie -----
    // Ordres : {"cmd":"ecran","id":<id d'écran>} · {"cmd":"charger","fichier":"…","son":false} · {"cmd":"montrer"}
    // {"cmd":"cacher"} · {"cmd":"lecture"} · {"cmd":"pause"} · {"cmd":"aller","t":12.5} · {"cmd":"stop"}
    // {"cmd":"frequence","hz":50} · {"cmd":"etat"} · {"cmd":"quitter"} · {"cmd":"souris","ecran":<id, 0 = libre>}
    // {"cmd":"zone","x":…,"y":…,"l":…,"h":…,"id":<écran>,"niveau":"ecran"|"fenetre","devant":true,"fenetre":<n° de la fenêtre de test>} · {"cmd":"taille","reelle":true}
    // Événements : pret, temps, fin, qualite, erreur, frequence, etat, bureau.
    app.setActivationPolicy(.accessory)
    lecteur = Lecteur(ecran: ecranVideoprojecteur(id: nil))
    lecteur.fenetre.alphaValue = 0
    lecteur.fenetre.ignoresMouseEvents = true
    demarrerVerrouSouris()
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
                case "zone":
                    let n = { (k: String) in (o[k] as? NSNumber)?.doubleValue ?? 0 }
                    if let f = o["fenetre"] as? NSNumber { lecteur.fenetreRegie = f.intValue }
                    lecteur.placer(x: n("x"), y: n("y"), l: n("l"), h: n("h"), id: (o["id"] as? NSNumber)?.uint32Value,
                                   niveau: o["niveau"] as? String ?? "ecran", devant: o["devant"] as? Bool ?? false)
                case "taille":
                    lecteur.tailleReelle = o["reelle"] as? Bool ?? false
                    lecteur.ajusterCalque()
                case "fondu":
                    lecteur.fondu = min(10, max(0, (o["s"] as? NSNumber)?.doubleValue ?? 0))
                case "souris":
                    let id = (o["ecran"] as? NSNumber)?.uint32Value ?? 0
                    if id != ecranSansSouris { ecranSansSouris = id; if id != 0 { retenirSouris() } }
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
    envoyer(["ev": "demarre", "version": "1.6", "bureaux": cgsBureaux != nil && cgsAjouter != nil])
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
