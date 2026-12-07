#!/bin/bash
# يبني حزمة التوزيع لماك: يوقّع الحزمة ثم يصنع DMG و zip.
#
# الاستعمال:  bash installer/make_dmg.sh [arm64|x64]
#
# وضعان، يُختاران تلقائياً من متغيّرات البيئة:
#
#   1) توقيع رسمي (Developer ID) + notarization من Apple — يُفعَّل إذا وُجد MACOS_SIGN_IDENTITY:
#        MACOS_SIGN_IDENTITY   اسم الشهادة كما يظهر في keychain، مثل:
#                              "Developer ID Application: Enezy1 (ABCDE12345)"
#        وبيانات التوثيق بأحد الشكلين (المفتاح أأفضل في CI):
#          أ) مفتاح App Store Connect API:
#             NOTARY_KEY (مسار ملف .p8) · NOTARY_KEY_ID · NOTARY_ISSUER_ID
#          ب) Apple ID بكلمة مرور خاصة بالتطبيق:
#             NOTARY_APPLE_ID · NOTARY_PASSWORD · NOTARY_TEAM_ID
#        في هذا الوضع يشترط السكربت بيانات التوثيق ويرفض المتابعة بدونها: نسخة موقّعة بلا
#        notarization تبقى محجوبة عند أول فتح، فلا فائدة من نشرها.
#
#   2) توقيع ذاتي (ad-hoc) بلا حساب Apple — الوضع الافتراضي حين لا توجد الشهادة.
#      يمنع رسالة «التطبيق تالف»، لكن macOS يبقى يحجب التطبيق حتى يفتحه المستخدم بالزر الأيمن.
#
# النتيجة تُكتب في dist/macos-signing-status.txt: إمّا notarized أو adhoc — يقرأها خط الإنتاج
# ليكتب في ملاحظات الإصدار التعليمات المناسبة للمستخدم.
set -euo pipefail

ARCH="${1:-arm64}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP="dist/pdf2md.app"
DMG="dist/pdf2md-macos-${ARCH}.dmg"
ZIP="dist/pdf2md-macos-${ARCH}.zip"
ENTITLEMENTS="installer/entitlements.plist"
STATUS_FILE="dist/macos-signing-status.txt"

if [ ! -d "$APP" ]; then
  echo "الحزمة غير موجودة: $APP — شغّل: python -m PyInstaller pdf2md.spec --noconfirm" >&2
  exit 1
fi

write_status() {
  printf '%s\n' "$1" > "$STATUS_FILE"
  echo "حالة التوقيع: $1"
}

# يوقّع كل ملف تنفيذي داخل الحزمة من الأعمق إلى الخارج. --deep لا يصلح هنا: هو يوقّع بترتيب
# غير مضمون ولا يمرّر --options runtime لكل ملف، و notarization يرفض الحزمة إن بقي ملف واحد بلا
# Hardened Runtime.
sign_nested_binaries() {
  local identity="$1"
  echo "→ توقيع الملفات التنفيذية والمكتبات داخل الحزمة"
  while IFS= read -r -d '' file_path; do
    if file -b "$file_path" | grep -q "Mach-O"; then
      codesign --force --options runtime --timestamp --sign "$identity" "$file_path" >/dev/null
    fi
  done < <(find "$APP" -depth -type f -print0)

  echo "→ توقيع الحزم المضمَّنة"
  while IFS= read -r -d '' bundle_path; do
    codesign --force --options runtime --timestamp --sign "$identity" "$bundle_path" >/dev/null
  done < <(find "$APP" -depth -type d \
    \( -name "*.app" -o -name "*.framework" -o -name "*.bundle" -o -name "*.xpc" \) -print0)
}

notarize() {
  local target="$1"
  echo "→ إرسال للتوثيق: $(basename "$target") (قد يستغرق دقائق)"
  xcrun notarytool submit "$target" "${NOTARY_ARGS[@]}" --wait
}

IDENTITY="${MACOS_SIGN_IDENTITY:-}"

if [ -z "$IDENTITY" ]; then
  # ---------------------------------------------------------- توقيع ذاتي
  echo "→ لا توجد شهادة Developer ID — توقيع ذاتي (ad-hoc)"
  codesign --force --deep --sign - "$APP"

  echo "→ فحص التوقيع"
  codesign --verify --deep --strict "$APP" && echo "التوقيع سليم."

  echo "→ حزمة DMG"
  STAGING="$(mktemp -d)"
  cp -R "$APP" "$STAGING/"
  ln -s /Applications "$STAGING/Applications"
  rm -f "$DMG"
  hdiutil create -volname "pdf2md" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null
  rm -rf "$STAGING"

  echo "→ حزمة zip (للنقل دون DMG)"
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

  write_status adhoc
  ls -lh "$DMG" "$ZIP"
  exit 0
fi

# ------------------------------------------------------------ توقيع رسمي
if [ ! -f "$ENTITLEMENTS" ]; then
  echo "ملف الصلاحيات غير موجود: $ENTITLEMENTS" >&2
  exit 1
fi

if ! security find-identity -v -p codesigning | grep -F "$IDENTITY" >/dev/null; then
  echo "الشهادة غير موجودة في keychain المشغّل: $IDENTITY" >&2
  echo "تأكد من استيراد ملف .p12 قبل تشغيل هذا السكربت." >&2
  exit 1
fi

if [ -n "${NOTARY_KEY:-}" ]; then
  : "${NOTARY_KEY_ID:?NOTARY_KEY_ID ناقص}" "${NOTARY_ISSUER_ID:?NOTARY_ISSUER_ID ناقص}"
  NOTARY_ARGS=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
  echo "→ التوثيق بمفتاح App Store Connect API"
elif [ -n "${NOTARY_APPLE_ID:-}" ]; then
  : "${NOTARY_PASSWORD:?NOTARY_PASSWORD ناقص}" "${NOTARY_TEAM_ID:?NOTARY_TEAM_ID ناقص}"
  NOTARY_ARGS=(--apple-id "$NOTARY_APPLE_ID" --password "$NOTARY_PASSWORD" --team-id "$NOTARY_TEAM_ID")
  echo "→ التوثيق بحساب Apple ID"
else
  echo "شهادة Developer ID موجودة لكن بيانات التوثيق ناقصة." >&2
  echo "أضف مفتاح App Store Connect API (NOTARY_KEY + NOTARY_KEY_ID + NOTARY_ISSUER_ID)" >&2
  echo "أو حساب Apple ID (NOTARY_APPLE_ID + NOTARY_PASSWORD + NOTARY_TEAM_ID)." >&2
  exit 1
fi

echo "→ التوقيع بشهادة: $IDENTITY"
sign_nested_binaries "$IDENTITY"

echo "→ توقيع الحزمة مع Hardened Runtime والصلاحيات"
codesign --force --options runtime --timestamp \
  --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$APP"

echo "→ فحص التوقيع"
codesign --verify --deep --strict --verbose=2 "$APP"

# التوثيق يتم على zip أولاً، حتى تُثبَّت التذكرة على الحزمة نفسها (staple) قبل بناء الـ DMG —
# وإلا احتاج المستخدم اتصالاً بالإنترنت عند أول فتح.
echo "→ حزمة zip للتوثيق"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

notarize "$ZIP"

echo "→ تثبيت التذكرة على التطبيق"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

echo "→ حزمة DMG"
STAGING="$(mktemp -d)"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
rm -f "$DMG"
hdiutil create -volname "pdf2md" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGING"

echo "→ توقيع الـ DMG"
codesign --force --timestamp --sign "$IDENTITY" "$DMG"

notarize "$DMG"

echo "→ تثبيت التذكرة على الـ DMG"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

# نعيد بناء الـ zip من الحزمة الموثّقة، فالتذكرة بداخلها.
echo "→ حزمة zip نهائية"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

echo "→ فحص Gatekeeper"
spctl -a -vvv -t exec "$APP" || true

write_status notarized
ls -lh "$DMG" "$ZIP"
