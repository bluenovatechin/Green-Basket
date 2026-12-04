// POST multipart/form-data { file } (admin only) -> { url } of the image stored in Cloudflare R2.
// The admin panel shrinks photos to max 800 px WebP before uploading, so files are small.
// Secrets: R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_BUCKET, R2_PUBLIC_URL (e.g. https://img.greenbasket.in)
import { AwsClient } from "npm:aws4fetch@1.0.20";
import { requireUser } from "../_shared/db.ts";
import { env, handleError, HttpError, json, preflight } from "../_shared/http.ts";

const TYPES: Record<string, string> = { "image/webp": "webp", "image/jpeg": "jpg", "image/png": "png" };
const MAX_BYTES = 2 * 1024 * 1024;

function detectImageExt(bytes: Uint8Array): string | null {
  if (bytes.length < 12) return null;
  // PNG: 89 50 4E 47
  if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) return "png";
  // JPEG: FF D8 FF
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return "jpg";
  // WebP: RIFF....WEBP
  if (
    bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46 &&
    bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50
  ) return "webp";
  return null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return preflight(req);
  try {
    const { role } = await requireUser(req);
    if (role !== "admin" && role !== "manager") throw new HttpError(403, "FORBIDDEN");

    const form = await req.formData();
    const file = form.get("file");
    if (!(file instanceof File)) throw new HttpError(400, "INVALID_REQUEST");
    if (file.size > MAX_BYTES) throw new HttpError(400, "IMAGE_TOO_LARGE");

    const bytes = new Uint8Array(await file.arrayBuffer());
    const detectedExt = detectImageExt(bytes);
    const claimedExt = TYPES[file.type];
    if (!detectedExt || (claimedExt && claimedExt !== detectedExt)) {
      throw new HttpError(400, "UNSUPPORTED_IMAGE_TYPE");
    }

    const key = `products/${crypto.randomUUID()}.${detectedExt}`;
    const contentType = detectedExt === "png" ? "image/png" : detectedExt === "jpg" ? "image/jpeg" : "image/webp";
    const r2 = new AwsClient({
      accessKeyId: env("R2_ACCESS_KEY_ID"),
      secretAccessKey: env("R2_SECRET_ACCESS_KEY"),
      service: "s3",
      region: "auto",
    });
    const res = await r2.fetch(`https://${env("R2_ACCOUNT_ID")}.r2.cloudflarestorage.com/${env("R2_BUCKET")}/${key}`, {
      method: "PUT",
      body: bytes,
      headers: { "Content-Type": contentType, "Cache-Control": "public, max-age=31536000, immutable" },
    });
    if (!res.ok) throw new Error(`R2 upload failed: ${res.status} ${await res.text()}`);

    return json({ url: `${env("R2_PUBLIC_URL")}/${key}` }, 200, req);
  } catch (e) {
    return handleError(e, req);
  }
});
