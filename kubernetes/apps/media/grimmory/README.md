# Grimmory et Shelfmark

Grimmory utilise le chart TrueCharts `app-template`, avec Homepage et MariaDB comme dépendance intégrée au déploiement. MariaDB réutilise la substitution Flux existante `CNPG_PASSWD` pour les mots de passe utilisateur et root. La route Envoy ne fait pas de forward-auth : Grimmory gère lui-même la connexion OIDC à Authelia.

## Première connexion

1. Après la synchronisation Flux, ouvre immédiatement `https://grimmory.<domaine>` et crée l’admin local. La création du premier admin est accessible publiquement tant qu’aucun compte n’existe.
2. Sur `https://grimmory.<domaine>`, ouvre **Settings → Authentication → OIDC Provider Configuration**. Saisis `Authelia`, le client `grimmory`, le secret correspondant à `GRIMMORY_OIDC_CLIENT_SECRET`, l’issuer `https://auth.<domaine>` et les scopes `openid profile email`. Pour les claims, utilise `preferred_username`, `name` et `email`. Le callback est `https://grimmory.<domaine>/oauth2-callback`.
3. Lance **Test Connection**, enregistre puis active OIDC. Garde le login local pour l’admin de secours et le compte technique. Les groupes Authelia `members` et `all_access` peuvent se connecter aux deux applications avec le 2FA.

## Rôles et bibliothèques

- **Shelfmark** attribue le rôle Admin à `all_access` à la connexion. Les utilisateurs qui n’appartiennent qu’à `members` restent non-admin.
- **Grimmory** : garde **Group Sync Mode → Disabled**. Connecte-toi une fois via Authelia pour créer le compte OIDC `jgareau`, puis utilise l’admin local pour donner le rôle **Admin** à ce compte précis. Appartenir à `all_access` autorise la connexion, mais ne donne pas de rôle dans Grimmory. Les admins Grimmory ont accès à toutes les bibliothèques.
- La synchronisation sert à appliquer des permissions ou des accès aux bibliothèques d’après les groupes OIDC. Pour les comptes qui correspondent à un groupe configuré, **Replace** remplace les attributions individuelles ; **Additive** ajoute les accès sans révoquer les droits déjà accordés.

## Stockage des livres

Le volume `/books` utilise le chemin NFS `${NFS_SERVER}:${NFS_MEDIAS_PATH}/books`. Les répertoires de bibliothèques par utilisateur se trouvent sous ce chemin. Aucun backup du contenu NFS de `/books` n’est configuré. Le répertoire doit exister sur le serveur et être accessible en écriture par UID/GID `568`, utilisé par Grimmory. L’application démarre directement en non-root ; elle ne peut donc pas corriger les permissions toute seule. BookDrop n’est pas monté : les livres passent directement par l’API Shelfmark vers les bibliothèques.

## Sauvegardes

- **`/app/data`** : VolSync/Restic aux valeurs par défaut du chart, comme les autres PVC : quotidien à `00:00`, 5 sauvegardes quotidiennes, 4 hebdomadaires, 3 mensuelles et 1 annuelle. Cette sauvegarde ne couvre pas la base MariaDB ; les deux couvertures sont séparées.
- **MariaDB** : `mariadb-dump --single-transaction --quick` quotidien à `04:15`, envoyé par Restic dans le dépôt `s3:${BACKBLAZE_URL}/${BACKBLAZE_BUCKET}/grimmory/mariadb`, avec la même rétention quotidienne/hebdomadaire/mensuelle/annuelle que VolSync. VolSync utilise le sous-dossier voisin `grimmory/volsync`. Un dump complet est produit chaque jour ; Restic ne transfère que les blocs absents du dépôt.
- Les valeurs restent hors de Git : le `Secret` Restic ne contient que des substitutions Flux existantes (`BACKBLAZE_*`), et les identifiants MariaDB viennent du Secret `grimmory-mariadbcreds` généré par le chart.
- Les **livres sur NFS ne sont pas couverts** par ces sauvegardes. Ils doivent être protégés par la politique de sauvegarde du serveur NFS.
- Sur B2, configure la règle de cycle de vie **Keep only the last version of the file** pour supprimer les anciennes versions cachées par Restic.

Pour restaurer la base, crée une base `grimmory` vide, arrête Grimmory, restaure le snapshot Restic du jour choisi en local, puis exécute `mariadb grimmory < grimmory.sql` avant de redémarrer. Pour `/app/data`, restaure le PVC VolSync vers un PVC temporaire, inspecte-le, puis recrée le PVC de l’application depuis cette copie. Teste les deux restaurations avant de considérer la procédure comme validée.

## Un envoi privé par utilisateur

1. Dans Grimmory, crée une bibliothèque avec un dossier distinct sous `/books` pour chaque utilisateur. Attribue uniquement sa bibliothèque à chaque compte OIDC non-admin. Si tu actives l’auto-création des comptes, ne leur attribue aucune bibliothèque par défaut.
2. Dans Shelfmark, sous **Settings → Users & Requests → Visible Self-Settings Sections**, désactive **Delivery** avant d’activer l’envoi. Sinon, les utilisateurs peuvent modifier eux-mêmes la bibliothèque de destination. L’admin conserve l’accès aux réglages par utilisateur.
3. Dans Grimmory, crée un compte local dédié à Shelfmark, non-admin, avec le droit d’envoi sur les bibliothèques cibles. Pour que les livres soient visibles sans intervention, donne-lui aussi le droit de réindexer ces bibliothèques (`Manage Library`), ou configure un scan automatique dans Grimmory.
4. Dans les réglages de téléchargement de Shelfmark, choisis **Grimmory (API)** → **Specific Library**, avec `http://grimmory-app-template.grimmory.svc.cluster.local:6060` et ce compte local. Pour la destination globale obligatoire, utilise une bibliothèque de transit distincte, visible uniquement des admins et du compte technique. N’utilise ni BookDrop ni la bibliothèque d’un utilisateur comme destination par défaut.
5. Dans Shelfmark, associe chaque utilisateur à sa bibliothèque **et** au dossier voulu dans ses réglages de livraison. Fais l’attribution avant de l’inviter à télécharger. Le compte technique effectue l’envoi : le jeton OIDC de l’utilisateur n’est pas transmis à Grimmory.

Teste avec deux comptes non-admin : chacun envoie un EPUB différent et ne voit que le sien dans Grimmory. Vérifie qu’ils ne peuvent pas changer leur destination dans Shelfmark et qu’un compte sans destination explicite envoie seulement vers le transit. Shelfmark continue d’utiliser le mode dossier pour les livres audio.
