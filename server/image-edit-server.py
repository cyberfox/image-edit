import io
import logging
import os
import uuid
import threading
import time
from datetime import datetime, timedelta
from typing import Optional, Dict, Any

from PIL import Image
import torch
from fastapi import FastAPI, UploadFile, File, Form, HTTPException
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel, Field, validator, field_validator
from concurrent.futures import ThreadPoolExecutor

from diffusers import QwenImageEditPlusPipeline

# -----------------------
# Logging Configuration
# -----------------------
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s - %(name)s - %(levelname)s - %(message)s"
)
logger = logging.getLogger(__name__)

# -----------------------
# Config
# -----------------------
RESULTS_DIR = os.path.abspath("./results")
os.makedirs(RESULTS_DIR, exist_ok=True)

# Model timeout configuration (in minutes)
MODEL_TIMEOUT_MINUTES = float(os.environ.get("MODEL_TIMEOUT_MINUTES", "60"))

# Validation limits
MAX_PROMPT_LENGTH = 2000
MAX_NEGATIVE_PROMPT_LENGTH = 1000
MAX_IMAGE_SIZE_PIXELS = 2048  # Max dimension (width or height)
MAX_IMAGES = 3
MAX_STEPS = 100
MIN_STEPS = 1
MAX_SEED = 2**31 - 1
MIN_SEED = 0

# Limit concurrent jobs; start with 1 to avoid OOM, raise to 2 if GPUs can handle it.
EXECUTOR = ThreadPoolExecutor(max_workers=1)

# -----------------------
# Shared job state
# -----------------------
class Job(BaseModel):
    id: str
    status: str            # "queued" | "running" | "succeeded" | "failed" | "cancelled"
    progress: float = 0.0  # 0..100
    prompt: str
    created_at: str
    error: Optional[str] = None
    result_path: Optional[str] = None
    steps: int = 50

JOBS: Dict[str, Job] = {}
CANCELLED_JOBS: set = set()
CANCELLED_LOCK = threading.Lock()
JOBS_LOCK = threading.Lock()

# -----------------------
# Model management
# -----------------------
PIPELINE: Optional[QwenImageEditPlusPipeline] = None
PIPELINE_LOCK = threading.Lock()
LAST_REQUEST_TIME = time.time()
UNLOAD_TIMER = None

def load_model():
    global PIPELINE
    print(f"Loading model... (timeout set to {MODEL_TIMEOUT_MINUTES} minutes)")
    PIPELINE = QwenImageEditPlusPipeline.from_pretrained(
        "Qwen/Qwen-Image-Edit-2511",
#        "models",
        torch_dtype=torch.bfloat16,
        device_map="balanced",     # or "auto", "balanced_low_0"
        # max_memory={0: "20GiB", 1: "20GiB"},  # uncomment/tune if needed
    )
    
    # Optional memory savers
    PIPELINE.enable_attention_slicing()
    PIPELINE.vae.enable_slicing()
    PIPELINE.vae.enable_tiling()
    # If you have xFormers and want it:
    # PIPELINE.enable_xformers_memory_efficient_attention()
    print("Model loaded successfully")

def unload_model():
    global PIPELINE
    if PIPELINE is not None:
        print("Unloading model from GPU memory...")
        del PIPELINE
        PIPELINE = None
        if torch.cuda.is_available():
            torch.cuda.empty_cache()
        print("Model unloaded successfully")

def check_and_unload_model():
    global UNLOAD_TIMER
    with PIPELINE_LOCK:
        # Check if any jobs are still running or queued
        with JOBS_LOCK:
            active_jobs = any(j.status in ("queued", "running") for j in JOBS.values())

        if active_jobs:
            # Don't unload while jobs are active, reschedule check
            schedule_unload_check()
            return

        current_time = time.time()
        if current_time - LAST_REQUEST_TIME >= MODEL_TIMEOUT_MINUTES * 60:
            unload_model()
        else:
            # Schedule next check
            schedule_unload_check()

def schedule_unload_check():
    global UNLOAD_TIMER
    if UNLOAD_TIMER is not None:
        UNLOAD_TIMER.cancel()
    UNLOAD_TIMER = threading.Timer(MODEL_TIMEOUT_MINUTES * 60, check_and_unload_model)
    UNLOAD_TIMER.daemon = True
    UNLOAD_TIMER.start()

def ensure_model_loaded():
    global LAST_REQUEST_TIME
    with PIPELINE_LOCK:
        LAST_REQUEST_TIME = time.time()
        if PIPELINE is None:
            load_model()
        schedule_unload_check()

# Load model on startup
ensure_model_loaded()

app = FastAPI(title="Qwen Image Edit API")

# Add CORS middleware for web app
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],  # In production, specify your domain
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

# Mount static files for web interface
if os.path.exists("./static"):
    app.mount("/static", StaticFiles(directory="static", html=True), name="static")
    
    # Redirect root to web app
    from fastapi.responses import RedirectResponse
    
    @app.get("/")
    def read_root():
        return RedirectResponse(url="/static/index.html")

# -----------------------
# Helpers
# -----------------------
def _set_job(job_id: str, **updates: Any) -> None:
    with JOBS_LOCK:
        j = JOBS[job_id]
        for k, v in updates.items():
            setattr(j, k, v)

def _is_job_cancelled(job_id: str) -> bool:
    """Check if a job has been cancelled."""
    with CANCELLED_LOCK:
        return job_id in CANCELLED_JOBS

def _save_pil(img: Image.Image, job_id: str) -> str:
    filename = f"{job_id}.png"
    out_path = os.path.join(RESULTS_DIR, filename)
    img.save(out_path)
    return out_path

import inspect

def _run_edit(job_id, images, prompt, negative_prompt, steps, true_cfg_scale, seed):
    logger.info(f"Starting job {job_id} with {len(images)} image(s), steps={steps}")

    # Check if job was cancelled before starting
    if _is_job_cancelled(job_id):
        _set_job(job_id, status="cancelled", progress=0.0)
        logger.info(f"Job {job_id} was cancelled before starting")
        return

    try:
        _set_job(job_id, status="running", progress=0.0)

        # Ensure model is loaded before processing
        ensure_model_loaded()

        gen = torch.manual_seed(seed) if seed is not None else torch.Generator()

        # discover what tensors the pipeline allows to pass into the callback
        allowed = []
        if hasattr(PIPELINE, "_callback_tensor_inputs"):
            # Common choices you'd want if present
            for name in ["latents", "prompt_embeds", "negative_prompt_embeds"]:
                if name in PIPELINE._callback_tensor_inputs:
                    allowed.append(name)

        # progress callback (fires every denoise step)
        def on_step_end(pipe, step, timestep, cb_kwargs):
            # Check for cancellation on each step
            if _is_job_cancelled(job_id):
                logger.info(f"Job {job_id} cancelled during generation")
                raise Exception("Job cancelled by user")

            # step is 0-indexed; convert to percentage based on your requested steps
            pct = (step + 1) / max(steps, 1) * 100.0
            _set_job(job_id, progress=min(100.0, round(pct, 1)))
            return cb_kwargs  # important: must return this dict

        # Convert images to RGB - handle both single image and list
        if isinstance(images, list):
            processed_images = [img.convert("RGB") for img in images]
        else:
            processed_images = [images.convert("RGB")]

        call_kwargs = dict(
            image=processed_images,
            prompt=prompt,
            negative_prompt=negative_prompt,
            num_inference_steps=steps,
            true_cfg_scale=true_cfg_scale,
            generator=gen,
            callback_on_step_end=on_step_end,
        )
        # Only pass tensor list if we have any valid names; otherwise omit it.
        if allowed:
            call_kwargs["callback_on_step_end_tensor_inputs"] = allowed

        out = PIPELINE(**call_kwargs)

        img = out.images[0]
        path = _save_pil(img, job_id)
        _set_job(job_id, status="succeeded", result_path=path, progress=100.0)
        logger.info(f"Job {job_id} completed successfully")

    except Exception as e:
        logger.error(f"Job {job_id} failed: {str(e)}")
        _set_job(job_id, status="failed", error=str(e))

# -----------------------
# Routes
# -----------------------
@app.get("/health", response_model=HealthResponse)
def health():
    with PIPELINE_LOCK:
        model_loaded = PIPELINE is not None
        time_since_last_request = time.time() - LAST_REQUEST_TIME
        minutes_since_last_request = time_since_last_request / 60
    
    return HealthResponse(
        ok=True,
        model="Qwen/Qwen-Image-Edit-2511",
        model_loaded=model_loaded,
        timeout_minutes=MODEL_TIMEOUT_MINUTES,
        minutes_since_last_request=round(minutes_since_last_request, 2),
        minutes_until_unload=round(max(0, MODEL_TIMEOUT_MINUTES - minutes_since_last_request), 2) if model_loaded else None
    )

@app.post("/model/unload")
def manual_unload():
    with PIPELINE_LOCK:
        if PIPELINE is not None:
            unload_model()
            return {"status": "Model unloaded successfully"}
        else:
            return {"status": "Model was not loaded"}

class ErrorDetail(BaseModel):
    field: Optional[str] = None
    message: str


class ErrorResponse(BaseModel):
    error: str
    details: Optional[list[ErrorDetail]] = None


class SubmitResponse(BaseModel):
    job_id: str
    status: str


class JobStatusResponse(BaseModel):
    id: str
    status: str
    progress: float
    prompt: str
    result_url: Optional[str] = None
    error: Optional[str] = None
    created_at: str
    steps: int


class HealthResponse(BaseModel):
    ok: bool
    model: str
    model_loaded: bool
    timeout_minutes: float
    minutes_since_last_request: float
    minutes_until_unload: Optional[float] = None


class EditRequest(BaseModel):
    prompt: str = Field(..., min_length=1, max_length=MAX_PROMPT_LENGTH)
    negative_prompt: str = Field(default=" ", max_length=MAX_NEGATIVE_PROMPT_LENGTH)
    num_inference_steps: int = Field(default=50, ge=MIN_STEPS, le=MAX_STEPS)
    true_cfg_scale: float = Field(default=4.0, ge=1.0, le=20.0)
    seed: Optional[int] = Field(None, ge=MIN_SEED, le=MAX_SEED)

    @field_validator("prompt")
    @classmethod
    def prompt_not_empty(cls, v):
        if not v or not v.strip():
            raise ValueError("prompt cannot be empty")
        return v.strip()

def _validate_image(data: bytes, field_name: str) -> Image.Image:
    """Validate and load an image, checking for corruption and size limits."""
    try:
        image = Image.open(io.BytesIO(data))
        # Verify the image is valid by loading it
        image.load()
        
        # Check image dimensions
        width, height = image.size
        if width > MAX_IMAGE_SIZE_PIXELS or height > MAX_IMAGE_SIZE_PIXELS:
            raise ValueError(
                f"Image {field_name} exceeds maximum dimension of {MAX_IMAGE_SIZE_PIXELS} pixels "
                f"(got {width}x{height})"
            )
        
        # Convert to RGB if necessary
        if image.mode in ("RGBA", "P", "L"):
            image = image.convert("RGB")
        
        return image
    except ValueError:
        raise
    except Exception:
        raise ValueError(f"Invalid image {field_name}: file is corrupted or not a valid image")


@app.post("/edit", response_model=SubmitResponse)
async def submit_edit(
    file: UploadFile = File(..., description="Input image (required)"),
    file2: Optional[UploadFile] = File(None, description="Optional second image"),
    file3: Optional[UploadFile] = File(None, description="Optional third image"),
    prompt: str = Form(...),
    negative_prompt: str = Form(" "),
    num_inference_steps: int = Form(50),
    true_cfg_scale: float = Form(4.0),
    seed: Optional[int] = Form(None),
):
    # Validate form parameters using Pydantic model
    try:
        request = EditRequest(
            prompt=prompt,
            negative_prompt=negative_prompt,
            num_inference_steps=num_inference_steps,
            true_cfg_scale=true_cfg_scale,
            seed=seed,
        )
    except ValueError as e:
        logger.warning(f"Validation error: {e}")
        raise HTTPException(
            status_code=422,
            detail={"error": "Validation failed", "details": [{"field": None, "message": str(e)}]}
        )

    # Read images into PIL - build a list
    images = []

    # First image is required
    data = await file.read()
    try:
        image = _validate_image(data, "file")
        images.append(image)
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))
    except Exception:
        raise HTTPException(status_code=400, detail="Invalid first image: file is corrupted or not a valid image")

    # Second image is optional
    if file2:
        data2 = await file2.read()
        try:
            image2 = _validate_image(data2, "file2")
            images.append(image2)
        except ValueError as e:
            raise HTTPException(status_code=400, detail=str(e))
        except Exception:
            raise HTTPException(status_code=400, detail="Invalid second image: file is corrupted or not a valid image")

    # Third image is optional
    if file3:
        data3 = await file3.read()
        try:
            image3 = _validate_image(data3, "file3")
            images.append(image3)
        except ValueError as e:
            raise HTTPException(status_code=400, detail=str(e))
        except Exception:
            raise HTTPException(status_code=400, detail="Invalid third image: file is corrupted or not a valid image")

    # Validate image count
    if len(images) > MAX_IMAGES:
        raise HTTPException(status_code=400, detail=f"Maximum {MAX_IMAGES} images allowed")

    job_id = uuid.uuid4().hex
    job = Job(
        id=job_id,
        status="queued",
        prompt=request.prompt,
        created_at=datetime.utcnow().isoformat(),
        steps=request.num_inference_steps,
    )
    with JOBS_LOCK:
        JOBS[job_id] = job

    # Enqueue work
    EXECUTOR.submit(
        _run_edit,
        job_id,
        images,
        request.prompt,
        request.negative_prompt,
        request.num_inference_steps,
        request.true_cfg_scale,
        request.seed,
    )

    return SubmitResponse(job_id=job_id, status="queued")

@app.get("/jobs/{job_id}", response_model=JobStatusResponse)
def get_job(job_id: str):
    global LAST_REQUEST_TIME

    # Update last request time to keep model alive while clients are polling
    with PIPELINE_LOCK:
        LAST_REQUEST_TIME = time.time()

    with JOBS_LOCK:
        job = JOBS.get(job_id)
        if not job:
            raise HTTPException(status_code=404, detail="job not found")
        
        # Don't leak internal paths; include a public URL if done
        result_url = None
        if job.result_path and os.path.exists(job.result_path):
            filename = os.path.basename(job.result_path)
            result_url = f"/results/{filename}"
        
        return JobStatusResponse(
            id=job.id,
            status=job.status,
            progress=job.progress,
            prompt=job.prompt,
            result_url=result_url,
            error=job.error,
            created_at=job.created_at,
            steps=job.steps
        )

@app.get("/results/{filename}")
def get_result(filename: str):
    path = os.path.join(RESULTS_DIR, filename)
    if not os.path.exists(path):
        raise HTTPException(status_code=404, detail="file not found")
    return FileResponse(path, media_type="image/png")

@app.delete("/results/{filename}")
def delete_result(filename: str):
    path = os.path.join(RESULTS_DIR, filename)
    if not os.path.exists(path):
        raise HTTPException(status_code=404, detail="file not found")
    os.remove(path)
    return {"status": "deleted"}

class CancelResponse(BaseModel):
    job_id: str
    status: str
    message: str

@app.post("/jobs/{job_id}/cancel", response_model=CancelResponse)
def cancel_job(job_id: str):
    """Cancel a running or queued job."""
    with JOBS_LOCK:
        job = JOBS.get(job_id)
        if not job:
            raise HTTPException(status_code=404, detail="job not found")

        # Can only cancel queued or running jobs
        if job.status not in ("queued", "running"):
            return CancelResponse(
                job_id=job_id,
                status=job.status,
                message=f"Job cannot be cancelled (status: {job.status})"
            )

        # Mark job as cancelled
        with CANCELLED_LOCK:
            CANCELLED_JOBS.add(job_id)

        _set_job(job_id, status="cancelled", error="Cancelled by user")

        logger.info(f"Job {job_id} cancellation requested")

        return CancelResponse(
            job_id=job_id,
            status="cancelled",
            message="Job cancellation requested"
        )
