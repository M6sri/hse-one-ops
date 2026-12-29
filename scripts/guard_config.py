#!/usr/bin/env python3
"""Refuse to run with an incomplete or unsafe configuration.

Kept as a script rather than inline shell so the fixture can prove each refusal
for real, instead of the workflow only looking correct.
"""
import os, sys

REQUIRED = ["B2_SOURCE_KEY_ID", "B2_SOURCE_APP_KEY", "B2_BACKUP_KEY_ID", "B2_BACKUP_APP_KEY",
            "B2_SOURCE_BUCKET", "B2_BACKUP_BUCKET", "B2_ENDPOINT", "B2_REGION", "AGE_RECIPIENT"]

def main():
    missing = [v for v in REQUIRED if not (os.environ.get(v) or "").strip()]
    if not missing:
        missing = [] if (os.environ.get("PROD_READONLY_DATABASE_URL") or "").strip() else ["PROD_READONLY_DATABASE_URL"]
    if missing:
        print("::error::missing configuration: " + " ".join(missing)); sys.exit(1)
    recipient = os.environ["AGE_RECIPIENT"]
    if not recipient.startswith("age1"):
        print("::error::AGE_RECIPIENT is not an age public key"); sys.exit(1)
    if os.environ["B2_SOURCE_BUCKET"] == os.environ["B2_BACKUP_BUCKET"]:
        print("::error::the backup bucket must be a different bucket from the attachments bucket"); sys.exit(1)
    if os.environ["B2_SOURCE_KEY_ID"] == os.environ["B2_BACKUP_KEY_ID"]:
        print("::error::the source and destination keys must be different identities"); sys.exit(1)
    print(f"configuration present: {len(REQUIRED)+1} of {len(REQUIRED)+1} (no values shown)")

if __name__ == "__main__":
    main()
