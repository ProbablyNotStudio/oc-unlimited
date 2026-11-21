"""Read-only: is a direct `opencode` turn still in flight?

Used by the rotation drain. The gateway monitor cannot see the direct CLI, so
an unfinished assistant row (or a queued user turn) on provider `opencode`
means a tunnel swap would cut a live stream and must wait.

Usage: python direct-cli-busy.py <opencode.db> <since_ms>
Prints a JSON array of session activity rows. Exits 1 on error.
"""
import sqlite3
import sys
import os


def main():
    db = os.path.abspath(sys.argv[1])
    since = int(sys.argv[2])
    try:
        conn = sqlite3.connect('file:' + db.replace(os.sep, '/') + '?mode=ro', uri=True, timeout=3)
        query = ' '.join([
            "SELECT s.id, s.time_archived, s.parent_id,",
            "(SELECT z.type FROM session_message z WHERE z.session_id=s.id ORDER BY z.seq DESC LIMIT 1) newest_type,",
            "(SELECT z.seq FROM session_message z WHERE z.session_id=s.id ORDER BY z.seq DESC LIMIT 1) newest_seq,",
            "(SELECT z.time_created FROM session_message z WHERE z.session_id=s.id ORDER BY z.seq DESC LIMIT 1) newest_time,",
            "(SELECT a.seq FROM session_message a WHERE a.session_id=s.id AND a.type='assistant' ORDER BY a.seq DESC LIMIT 1) assistant_seq,",
            "(SELECT a.time_created FROM session_message a WHERE a.session_id=s.id AND a.type='assistant' ORDER BY a.seq DESC LIMIT 1) assistant_time,",
            "(SELECT CASE WHEN json_extract(a.data,'$.time.completed') IS NOT NULL THEN 1 ELSE 0 END FROM session_message a WHERE a.session_id=s.id AND a.type='assistant' ORDER BY a.seq DESC LIMIT 1) assistant_completed,",
            "(SELECT json_extract(a.data,'$.model.providerID') FROM session_message a WHERE a.session_id=s.id AND a.type='assistant' ORDER BY a.seq DESC LIMIT 1) assistant_provider,",
            "(SELECT z.time_created FROM session_message z WHERE z.session_id=s.id AND z.type='user' ORDER BY z.seq DESC LIMIT 1) last_user_time",
            "FROM session_v2 s WHERE s.time_updated >= ?",
        ])
        rows = conn.execute(query, (since,)).fetchall()
        keys = (
            'id', 'time_archived', 'parent_id', 'newest_type', 'newest_seq',
            'newest_time', 'assistant_seq', 'assistant_time',
            'assistant_completed', 'assistant_provider', 'last_user_time',
        )
        import json
        print(json.dumps([dict(zip(keys, row)) for row in rows]))
        conn.close()
    except Exception as exc:
        import json
        print(json.dumps({'error': str(exc)}))
        sys.exit(1)


if __name__ == '__main__':
    main()
