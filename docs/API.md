# API Reference

This document describes the REST API for the ImageEdit server.

## Base URL

The API is served from the same host as the web application. By default:
- Local development: `http://localhost:8000`
- Production: `https://your-server.com`

## Endpoints

### Submit Image Edit

**POST** `/edit`

Submit an image for AI-powered editing based on a text prompt.

**Content-Type:** `multipart/form-data`

**Parameters:**

| Name | Type | Required | Description |
|------|------|----------|-------------|
| `file` | File | Yes | Primary input image (required) |
| `file2` | File | No | Optional second reference image |
| `file3` | File | No | Optional third reference image |
| `prompt` | String | Yes | Natural language description of desired changes |
| `negative_prompt` | String | No | Things to avoid in the output (default: `" "`) |
| `num_inference_steps` | Integer | No | Number of denoising steps (default: 50, range: 1-100) |
| `true_cfg_scale` | Float | No | Guidance scale (default: 4.0, range: 1.0-20.0) |
| `seed` | Integer | No | Random seed for reproducibility (optional, range: 0-2147483647) |

**Response:**

```json
{
  "job_id": "abc123def456",
  "status": "queued"
}
```

**Status Codes:**
- `200` - Job submitted successfully
- `400` - Invalid image or request
- `422` - Validation error (e.g., prompt too long)
- `500` - Server error

---

### Get Job Status

**GET** `/jobs/{job_id}`

Poll for the status and result of a submitted job.

**Response:**

```json
{
  "id": "abc123def456",
  "status": "succeeded",
  "progress": 100.0,
  "prompt": "Add a sunset background",
  "result_url": "/results/abc123def456.png",
  "error": null,
  "created_at": "2025-01-21T10:30:00.000000",
  "steps": 50
}
```

**Job Status Values:**
- `queued` - Job is waiting to be processed
- `running` - Job is currently being processed
- `succeeded` - Job completed successfully
- `failed` - Job encountered an error
- `cancelled` - Job was cancelled by user

**Status Codes:**
- `200` - Job status returned
- `404` - Job not found

---

### Cancel Job

**POST** `/jobs/{job_id}/cancel`

Cancel a running or queued job.

**Response:**

```json
{
  "job_id": "abc123def456",
  "status": "cancelled",
  "message": "Job cancellation requested"
}
```

**Status Codes:**
- `200` - Cancellation requested successfully
- `404` - Job not found
- `400` - Job cannot be cancelled (already completed)

**Notes:**
- Only jobs with `queued` or `running` status can be cancelled
- Cancellation is not instantaneous - the job will be marked as `cancelled` on the next poll
- Cancelled jobs will show "Job was cancelled" in the UI

---

### Download Result

**GET** `/results/{filename}`

Download a generated image result.

**Response:** Image file (PNG)

**Status Codes:**
- `200` - Image returned
- `404` - File not found

---

### Delete Result

**DELETE** `/results/{filename}`

Delete a generated image result.

**Response:**

```json
{
  "status": "deleted"
}
```

**Status Codes:**
- `200` - File deleted successfully
- `404` - File not found

---

### Health Check

**GET** `/health`

Check server and model status.

**Response:**

```json
{
  "ok": true,
  "model": "Qwen/Qwen-Image-Edit-2511",
  "model_loaded": true,
  "timeout_minutes": 60,
  "minutes_since_last_request": 5.0,
  "minutes_until_unload": 55.0
}
```

**Status Codes:**
- `200` - Health check successful

---

### Unload Model

**POST** `/model/unload`

Manually unload the AI model from GPU memory.

**Response:**

```json
{
  "status": "Model unloaded successfully"
}
```

**Status Codes:**
- `200` - Model unloaded (or was already unloaded)
- `500` - Error unloading model

**Notes:**
- The model will be automatically reloaded on the next request
- Useful for freeing GPU memory when the server is not in active use

---

## Web Application

**GET** `/`

Serves the web application interface.

**Response:** HTML page with the image editing UI.

---

## Static Files

**GET** `/static/{path}`

Serves static assets for the web application.

- `/static/index.html` - Web app entry point
- `/static/app.js` - Web app JavaScript
- `/static/style.css` - Web app stylesheet

---

## Validation Limits

The server enforces the following limits:

| Field | Maximum Value |
|-------|---------------|
| `prompt` | 2,000 characters |
| `negative_prompt` | 1,000 characters |
| `num_inference_steps` | 100 |
| Image dimension | 2,048 pixels (width or height) |
| Number of images | 3 |

---

## Error Responses

All errors return a JSON response with an error message:

```json
{
  "detail": "Invalid image: file is corrupted or not a valid image"
}
```

For validation errors (422 status):

```json
{
  "error": "Validation failed",
  "details": [
    {
      "field": "prompt",
      "message": "prompt exceeds max length of 2000 characters"
    }
  ]
}
```

---

## Rate Limiting

- Only 1 concurrent job is processed at a time
- If a job is hanging, it will block subsequent jobs
- Consider implementing job timeouts for production use

---

## Model Information

- **Model:** Qwen/Qwen-Image-Edit-2511
- **Auto-unload:** Model is unloaded after 60 minutes of inactivity (configurable via `MODEL_TIMEOUT_MINUTES` environment variable)
- **Memory:** Uses attention slicing and VAE slicing/tiling for memory efficiency
