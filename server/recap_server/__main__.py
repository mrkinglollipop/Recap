"""Commands: serve (default), migrate, rotate-epoch.

Settings come from the environment: RECAP_DATA_DIR (required, no default; the database is
`<data dir>/recap-server.sqlite` and the objects are under `<data dir>/objects/`), RECAP_HOST (default 127.0.0.1) and
RECAP_PORT (default 8850) for serve. The data directory must already exist: a server pointed at a missing mount must
not make itself a new, empty one.

rotate-epoch gives the database a new epoch. The restore runbook (SV5) runs it after putting back a backup copy,
which would otherwise keep the old epoch, so every phone sees the change and re-seeds (accounts-addendum.md 4.2)."""
import argparse
import logging
import sys


def main(argv=None):
    parser = argparse.ArgumentParser(prog='recap-server')
    commands = parser.add_subparsers(dest='command')
    serve = commands.add_parser('serve', help='run the API')
    serve.add_argument('--host', default=None)
    serve.add_argument('--port', type=int, default=None)
    commands.add_parser('migrate', help='create the database if needed and apply migrations')
    commands.add_parser('pending-migrations', help='list migrations not yet applied (changes nothing)')
    commands.add_parser('rotate-epoch', help='give the database a new epoch (after a restore)')
    restore = commands.add_parser('restore', help='replace the stopped database from a backup, discarding hosted state; stop the service first (Linux open-file check refuses if detected)')
    restore.add_argument('backup', help='SQLite backup file to restore')
    invite = commands.add_parser('hosted-invite-create', help='create a single-use hosted invitation')
    invite.add_argument('--expires-in-hours', type=int, default=168, help='1 to 720 hours (default 168)')
    revoke = commands.add_parser('hosted-invite-revoke', help='revoke an unused hosted invitation')
    revoke.add_argument('id', help='operator invitation ID, not the code')
    commands.add_parser('hosted-usage-report', help='show hosted account counts and costs, without content')
    confirm = commands.add_parser('hosted-spending-confirm', help='confirm cumulative hosted spending after an uncertain restore')
    confirm.add_argument('microusd', type=int, help='total spent or possibly spent, in whole microusd')
    commands.add_parser('export-deletions', help='export records for the separate deletion backup')
    reconcile = commands.add_parser('reconcile-deletions', help='replay separately backed-up deletion records while stopped')
    reconcile.add_argument('records', help='JSON file exported with export-deletions')
    commands.add_parser('maintenance', help='run due deletions, file cleanup and pending Apple revocations')
    move = commands.add_parser('mirror-audio-move', help='move complete mirror audio to the bucket (copy, check, free)')
    move.add_argument('--seconds', type=float, default=3600.0, help='stop after this long (default 3600)')
    check = commands.add_parser('mirror-audio-check', help='counts only: is every moved chunk in the bucket and readable')
    check.add_argument('--database', default=None, help='a restored copy to check instead of the live database')
    args = parser.parse_args(argv)
    logging.basicConfig(level=logging.INFO, format='%(levelname)s %(name)s: %(message)s')

    from .config import Config
    config = Config.from_env()
    if not config.data_dir.is_dir():
        sys.exit('RECAP_DATA_DIR must be an existing directory.')

    if args.command in ('hosted-invite-create', 'hosted-invite-revoke'):
        import json
        from . import clock, db, hosted_invites
        from .config import HOUR_MS
        if not config.database_path.is_file():
            sys.exit('No database. Run `recap-server migrate` first.')
        if args.command == 'hosted-invite-create':
            if not 1 <= args.expires_in_hours <= 720:
                parser.error('--expires-in-hours must be between 1 and 720.')
            with db.transaction(config.database_path) as conn:
                now = clock.SYSTEM.now_ms()
                result = hosted_invites.create(conn, now_ms=now, expires_at_ms=now + args.expires_in_hours * HOUR_MS)
            link = hosted_invites.invitation_link(config.public_url, result['code'])
            if link is not None:
                result['link'] = link
            print(json.dumps(result))
        else:
            with db.transaction(config.database_path) as conn:
                revoked = hosted_invites.revoke(conn, args.id, now_ms=clock.SYSTEM.now_ms())
            if not revoked:
                sys.exit('No unused, unexpired invitation with that ID.')
            print('Invitation revoked.')
        return

    if args.command == 'hosted-spending-confirm':
        from . import db, hosted_meter
        if not config.database_path.is_file():
            sys.exit('No database. Run `recap-server migrate` first.')
        try:
            with db.transaction(config.database_path) as conn:
                hosted_meter.confirm_restored_spending(conn, args.microusd)
        except ValueError as error:
            sys.exit(str(error))
        print('Restored hosted spending confirmed; the configured budget still applies.')
        return

    if args.command == 'hosted-usage-report':
        import json
        from . import clock, db, hosted_meter
        if not config.database_path.is_file():
            sys.exit('No database. Run `recap-server migrate` first.')
        with db.transaction(config.database_path) as conn:
            result = hosted_meter.report(conn, config, clock.SYSTEM.now_ms())
        print(json.dumps(result))
        return

    if args.command == 'pending-migrations':
        from .migrate import pending
        if not config.database_path.is_file():
            sys.exit('No database.')
        names = pending(config.database_path)
        print('Pending: ' + (', '.join(names) if names else 'none'))
        return
    if args.command == 'migrate':
        from .migrate import migrate
        applied = migrate(config.database_path)
        print('Applied: ' + (', '.join(applied) if applied else 'nothing new'))
        return
    if args.command in ('export-deletions', 'reconcile-deletions', 'maintenance'):
        import json
        from pathlib import Path
        from . import apple, apple_tokens, clock, deletion, storage
        store = storage.Storage(config.objects_dir)
        if args.command == 'export-deletions':
            print(json.dumps(deletion.exported(config)))
        elif args.command == 'reconcile-deletions':
            count = deletion.reconcile(config, store, json.loads(Path(args.records).read_text()), now_ms=clock.SYSTEM.now_ms())
            print(f'Reconciled: {count}')
        else:
            count = deletion.run_due(config, store, now_ms=clock.SYSTEM.now_ms())
            apple_tokens.AppleTokens(config, clock.SYSTEM, apple.http_post).retry()
            print(f'Deleted: {count}')
        return
    if args.command in ('mirror-audio-move', 'mirror-audio-check'):
        import json
        import time
        from pathlib import Path
        from . import clock, mirror_audio_bucket
        remote = mirror_audio_bucket.client()
        if remote is None:
            sys.exit('No bucket is set up (RECAP_PROCESSING_OBJECT_STORE_FILE).')
        try:
            if args.command == 'mirror-audio-check':
                database = Path(args.database) if args.database else config.database_path
                print(json.dumps(mirror_audio_bucket.check(config, remote, database)))
                return
            totals = {'moved': 0, 'failed': 0, 'purged': 0}
            deadline = time.monotonic() + args.seconds
            while time.monotonic() < deadline:
                done = mirror_audio_bucket.purge(config, remote, now_ms=clock.SYSTEM.now_ms())
                done.update(mirror_audio_bucket.move(config, remote, now_ms=clock.SYSTEM.now_ms(),
                                                     seconds=min(300.0, deadline - time.monotonic())))
                for name in totals:
                    totals[name] += done.get(name, 0)
                print(json.dumps(totals), flush=True)
                if not done['more'] and not done['moved'] and not done['purged']:
                    break
            return
        finally:
            mirror_audio_bucket.close(remote)
    if args.command == 'restore':
        from pathlib import Path
        from . import hosted_restore
        if not config.data_dir.is_dir():
            sys.exit('RECAP_DATA_DIR must be an existing directory.')
        try:
            previous, checkpointed = hosted_restore.restore_backup(config, Path(args.backup))
        except hosted_restore.RestoreError as error:
            sys.exit(str(error))
        print('Restored.')
        if previous is not None and not checkpointed and previous.exists():
            print(f'Warning: live database could not be checkpointed; moved it aside unchanged at {previous}')
        elif previous is not None and not checkpointed:
            print(f'Warning: no live database file was present; moved leftover sidecars aside unchanged at '
                  f'{previous} (sidecars -wal and -shm)')
        elif previous is not None:
            print(f'Previous database saved at {previous}')
        return
    if args.command == 'rotate-epoch':
        from . import db, epoch
        if not config.database_path.is_file():
            sys.exit('No database. Run `recap-server migrate` first.')
        with db.transaction(config.database_path) as conn:
            epoch.rotate(conn)
        print('Epoch rotated.')
        return

    import uvicorn
    from .app import create_app
    host = getattr(args, 'host', None) or config.host
    port = getattr(args, 'port', None) or config.port
    # access_log=False: uvicorn's access log prints the client's address on every request, and the server keeps no
    # addresses. One worker: the in-flight PUT count and BEGIN IMMEDIATE assume one process (addendum 4.1).
    # The Compose network has a fixed gateway used only by host-side Caddy. Uvicorn discards
    # forwarding headers from every other peer, so passkey throttles retain the public source.
    # Bound the request drain so an idle event stream cannot hold shutdown open.
    # Uvicorn then runs lifespan cleanup, which has its own 30-second drain for interrupted uploads.
    uvicorn.run(create_app(config), host=host, port=port, access_log=False, workers=1,
                proxy_headers=True, forwarded_allow_ips='172.30.0.1', timeout_graceful_shutdown=30)


if __name__ == '__main__':
    main()
