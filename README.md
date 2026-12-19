# ptero-wordpress

Egg Pterodactyla „WordPress + Redis": WordPress (nginx + PHP 8.3-FPM) z MariaDB i Redisem w jednym kontenerze, na jednym porcie HTTP. Powstał, żeby bazę i cache dostać „od ręki": przy pierwszym starcie baza i użytkownik tworzą się same i trafiają do `wp-config.php`, a wtyczka Redis Object Cache jest włączona.

## Szybki start

1. W panelu zaimportuj `egg-wordpress-redis.json` (Admin → Eggs → Import). Obraz `ghcr.io/klimastech/ptero-wordpress:latest` pobierze Wings przy starcie serwera.
2. Utwórz serwer z tym eggiem, wybierz jedną alokację (port HTTP). Ustaw `PUBLIC_HOST` (alias/domena serwera) albo `SITE_URL`.
3. Po starcie w konsoli pojawi się `WORDPRESS READY`. Dane logowania są w pliku `CREDENTIALS.txt` w plikach serwera.

HTTPS zapewnia reverse proxy (np. nginx), który przekazuje `X-Forwarded-Proto`.

## Aktualizacje obrazu

Workflow `.github/workflows/build.yml` przebudowuje obraz co poniedziałek (bez cache, z `--pull`), więc nowe i zrestartowane serwery dostają świeże PHP, nginx, MariaDB, Redis, WP-CLI i phpMyAdmina. WordPress i wtyczka Redis Object Cache są pobierane w najnowszej wersji przy pierwszym starcie serwera. Tagi: `latest` i `RRRRMMDD`.

Budowanie lokalne: `docker build -t ptero-wordpress .`

## Jak to działa

| Element | Szczegóły |
|---|---|
| Port | jeden: główna alokacja serwera (`SERVER_PORT`), nginx HTTP |
| Baza | MariaDB w kontenerze, tylko gniazdo unix (bez portu), dane w `mysql/`; tryb `external` pozwala użyć bazy z hosta baz panelu |
| Redis | w kontenerze, tylko gniazdo unix, cache bez zapisu na dysk, limit `REDIS_MAXMEMORY` |
| Uprawnienia | uid 988, root FS tylko do odczytu, wszystko w `/home/container` |
| Sekrety | losowe, w `.wp-secrets` i `CREDENTIALS.txt` (600) |
| WP-Cron | wyłączony w PHP, uruchamiany co 5 min przez entrypoint |

## Konsola panelu

`status`, `wp <args>`, `redis <args>`, `sql <zapytanie>`, `backup` (zrzut bazy do `backups/`), `stop`.

## phpMyAdmin

Pod `<SITE_URL>/phpmyadmin/` (ten sam port). Logowanie: użytkownik i hasło bazy z `CREDENTIALS.txt` (konto `root` jest zablokowane). Wyłączenie: `PMA_ENABLED=0`.

## Kopie zapasowe

Kopia z panelu obejmuje katalog serwera razem z plikami bazy. Dla spójnej kopii bazy wpisz najpierw `backup`.

## Licencja

MIT.
