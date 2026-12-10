// Presigned PUT uploader for LiveView external uploads.
// Uses HTTP PUT (not multipart POST), so it works identically on AWS S3,
// Cloudflare R2, Tigris, and MinIO once bucket CORS allows PUT.
export const GoodBaseS3 = (entries, onViewError) => {
  entries.forEach((entry) => {
    const {url, headers} = entry.meta
    const xhr = new XMLHttpRequest()

    onViewError(() => xhr.abort())

    xhr.onload = () => {
      if (xhr.status >= 200 && xhr.status < 300) {
        entry.progress(100)
      } else {
        entry.error()
      }
    }

    xhr.onerror = () => entry.error()

    xhr.upload.addEventListener("progress", (event) => {
      if (event.lengthComputable) {
        const percent = Math.round((event.loaded / event.total) * 100)
        if (percent < 100) entry.progress(percent)
      }
    })

    xhr.open("PUT", url, true)
    if (headers) {
      Object.entries(headers).forEach(([key, value]) => {
        xhr.setRequestHeader(key, value)
      })
    }
    xhr.send(entry.file)
  })
}

export const uploaders = {GoodBaseS3}
