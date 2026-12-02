# Régie Cassissium : versions

Ce dépôt sert aux mises à jour automatiques de la Régie Cassissium.

- `derniere-version.json` : numéro de la dernière version et nom de son fichier.
- `Cassissium-Regie-Mise-a-jour-<version>.cassmaj` : mise à jour légère signée. Chaque régie compatible (voir « depuis » dans derniere-version.json) la télécharge, vérifie sa signature, l'installe puis redémarre toute seule quand aucune séance n'est en cours.
- Les « releases » contiennent les installateurs complets (Windows et Mac).
- `companion/` : module Bitfocus Companion (`cassissium-regie-1.0.0.tgz`, à importer dans Companion › Modules) et page de boutons Stream Deck (`Cassissium-page-Stream-Deck.companionconfig`, à importer dans Companion › Import / Export).
- Depuis la 0.7.0, l'installateur complet contient l'outil vidéo ffmpeg (préparation des films multipistes) : une régie plus ancienne doit installer une fois la version complète 0.7.0.
- Depuis la 0.8.0 (Mac), l'image des films est lue par le module vidéo natif du Mac (QuickTime, 10 bits), livré dans la mise à jour légère.
