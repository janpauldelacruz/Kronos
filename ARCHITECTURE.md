# Kronos Architecture

Kronos is a decoder-only foundation model for financial K-line (candlestick) forecasting, pre-trained on data from 45+ global exchanges. Accepted at AAAI 2026.

Paper: https://arxiv.org/abs/2508.02739

## Repository Structure

```
Kronos/
├── model/                  # Core model implementation
│   ├── __init__.py         # Model registry
│   ├── kronos.py           # KronosTokenizer, Kronos, KronosPredictor
│   └── module.py           # Neural network building blocks
├── finetune/               # Fine-tuning pipeline (Qlib-based)
│   ├── config.py           # Hyperparameters and paths
│   ├── dataset.py          # QlibDataset (PyTorch Dataset)
│   ├── qlib_data_preprocess.py
│   ├── train_tokenizer.py  # Distributed tokenizer training
│   ├── train_predictor.py  # Distributed model training
│   ├── qlib_test.py        # Backtesting evaluation
│   └── utils/              # DDP setup, seed management
├── finetune_csv/           # Alternative fine-tuning from CSV files
│   ├── config_loader.py    # YAML config loader
│   ├── finetune_tokenizer.py
│   ├── finetune_base_model.py
│   ├── train_sequential.py # End-to-end single-GPU training
│   ├── configs/            # Example YAML configs
│   └── data/               # Sample HK stock data
├── webui/                  # Flask web interface
│   ├── app.py              # Flask app with REST API
│   ├── run.py              # Server launcher
│   └── templates/          # HTML templates
├── examples/               # Usage examples
│   ├── prediction_example.py
│   ├── prediction_batch_example.py
│   ├── prediction_wo_vol_example.py
│   └── kronos_edge/        # MetaTrader 5 integration
├── tests/                  # Regression tests
│   ├── test_kronos_regression.py
│   └── data/               # Test fixtures
├── figures/                # Documentation images
├── requirements.txt        # Python dependencies
└── README.md               # Getting started guide
```

## Two-Stage Architecture

Kronos uses a two-stage framework: a tokenizer converts continuous OHLCV data into discrete tokens, then an autoregressive transformer predicts future tokens.

### Stage 1: KronosTokenizer

**File:** `model/kronos.py` — class `KronosTokenizer`

Converts continuous K-line data (OHLCV) into hierarchical discrete tokens using Binary Spherical Quantization.

```
Input: [batch, seq_len, 6]  (open, high, low, close, volume, amount)
  │
  ├─ Linear embed → [batch, seq_len, d_model]
  ├─ Encoder TransformerBlocks × n_enc_layers
  ├─ Linear project → [batch, seq_len, codebook_dim]
  │
  ├─ BSQuantizer (Binary Spherical Quantization)
  │   ├─ Produces s1 tokens (coarse, first s1_bits)
  │   └─ Produces s2 tokens (fine, remaining s2_bits)
  │
  ├─ Linear post-quantize → [batch, seq_len, d_model]
  ├─ Decoder TransformerBlocks × n_dec_layers
  └─ Linear head → [batch, seq_len, 6]  (reconstructed OHLCV)
```

**Key methods:**
- `encode(x, half=False)` — OHLCV → token indices (s1, s2)
- `decode(indices, half=False)` — token indices → reconstructed OHLCV
- `forward(x)` — full encode-decode pass, returns reconstruction + quantization loss

**Token hierarchy:**
- `s1` tokens: 2^s1_bits values (typically 1024) — coarse structure
- `s2` tokens: 2^s2_bits values (typically 1024) — fine detail
- Combined codebook dimension: s1_bits + s2_bits

### Stage 2: Kronos Foundation Model

**File:** `model/kronos.py` — class `Kronos`

Decoder-only autoregressive transformer that predicts the next token given a sequence of past tokens.

```
Input: s1_ids, s2_ids, timestamps
  │
  ├─ HierarchicalEmbedding (fuses s1 + s2 embeddings)
  ├─ TemporalEmbedding (minute, hour, weekday, day, month)
  ├─ Token dropout
  │
  ├─ TransformerBlock × n_layers
  │   ├─ RMSNorm → MultiHeadAttention (with RoPE) → residual
  │   └─ RMSNorm → SwiGLU FeedForward → residual
  │
  ├─ RMSNorm
  │
  └─ DualHead
      ├─ s1_logits (coarse token prediction)
      └─ s2_logits (fine token prediction, conditioned on s1 via DependencyAwareLayer)
```

**Key methods:**
- `forward(s1_ids, s2_ids, stamp)` — full forward pass, returns s1 and s2 logits
- `decode_s1(s1_ids, s2_ids, stamp)` — predict s1 tokens, return context
- `decode_s2(context, s1_ids)` — predict s2 tokens conditioned on s1 and context

**Inference flow:** At each step, s1 is predicted first. The sampled s1 token is then fed into the DependencyAwareLayer (cross-attention) to condition the s2 prediction. This hierarchical decoding ensures s2 tokens are consistent with their coarse s1 counterparts.

## Neural Network Components

**File:** `model/module.py`

| Component | Purpose |
|---|---|
| `BinarySphericalQuantizer` | Quantizes continuous vectors to binary codes on a unit sphere |
| `BSQuantizer` | Wrapper that splits quantization into s1 (coarse) and s2 (fine) |
| `RMSNorm` | Root Mean Square normalization (replaces LayerNorm) |
| `FeedForward` | SwiGLU feed-forward network |
| `RotaryPositionalEmbedding` | Rotary position embeddings (RoPE) |
| `MultiHeadAttentionWithRoPE` | Causal self-attention with RoPE |
| `MultiHeadCrossAttentionWithRoPE` | Cross-attention for s2 conditioning |
| `HierarchicalEmbedding` | Combines s1 and s2 embeddings via learned fusion |
| `DependencyAwareLayer` | Cross-attention layer that conditions s2 on s1 |
| `TransformerBlock` | Pre-norm residual block (RMSNorm → Attention → RMSNorm → FFN) |
| `DualHead` | Two output projection heads for s1 and s2 logits |
| `TemporalEmbedding` | Embeds temporal features (minute, hour, weekday, day, month) |
| `DifferentiableEntropyFunction` | Custom autograd for entropy regularization in BSQ |

## Prediction Pipeline

**File:** `model/kronos.py` — class `KronosPredictor`

High-level API that handles the full prediction workflow:

```
Input DataFrame (OHLCV + timestamps)
  │
  ├─ Validate columns (open, high, low, close required; volume, amount optional)
  ├─ Extract temporal features via calc_time_stamps()
  ├─ Z-score normalize: x = (x - mean) / (std + 1e-5), clip to ±5
  │
  ├─ auto_regressive_inference()
  │   ├─ Encode input via KronosTokenizer.encode() → (s1_ids, s2_ids)
  │   ├─ For each prediction step:
  │   │   ├─ Kronos.decode_s1() → s1_logits, context
  │   │   ├─ Sample s1 token (temperature + top-k/top-p)
  │   │   ├─ Kronos.decode_s2(context, s1) → s2_logits
  │   │   ├─ Sample s2 token
  │   │   └─ Append to sliding window buffer (max_context)
  │   └─ KronosTokenizer.decode() → reconstructed OHLCV
  │
  ├─ Inverse normalize: preds = preds * (std + 1e-5) + mean
  └─ Return DataFrame with predicted open, high, low, close, volume, amount
```

**Key parameters:**
- `max_context`: Maximum sequence length (512 for small/base, 2048 for mini)
- `T`: Sampling temperature (higher = more diverse predictions)
- `top_p`: Nucleus sampling threshold
- `sample_count`: Number of forecast paths to generate and average

## Model Variants

| Model | Tokenizer | Context | Parameters | Hub |
|---|---|---|---|---|
| Kronos-mini | Kronos-Tokenizer-2k | 2048 | 4.1M | [NeoQuasar/Kronos-mini](https://huggingface.co/NeoQuasar/Kronos-mini) |
| Kronos-small | Kronos-Tokenizer-base | 512 | 24.7M | [NeoQuasar/Kronos-small](https://huggingface.co/NeoQuasar/Kronos-small) |
| Kronos-base | Kronos-Tokenizer-base | 512 | 102.3M | [NeoQuasar/Kronos-base](https://huggingface.co/NeoQuasar/Kronos-base) |
| Kronos-large | Kronos-Tokenizer-base | 512 | 499.2M | Not released |

## Data Format

**Input DataFrame requires:**

| Column | Type | Required |
|---|---|---|
| `open` | float | Yes |
| `high` | float | Yes |
| `low` | float | Yes |
| `close` | float | Yes |
| `volume` | float | No (fills 0) |
| `amount` | float | No (computed from volume × avg price) |
| `timestamps` | datetime | Yes (separate Series) |

**Temporal features extracted automatically:**

| Feature | Range |
|---|---|
| `minute` | 0–59 |
| `hour` | 0–23 |
| `weekday` | 0–6 |
| `day` | 1–31 |
| `month` | 1–12 |

## Fine-tuning

Two pipelines are available:

### Qlib Pipeline (`finetune/`)

For A-share market data via Microsoft Qlib. Uses distributed training with `torchrun`.

```bash
# 1. Preprocess data
python finetune/qlib_data_preprocess.py

# 2. Fine-tune tokenizer (multi-GPU)
torchrun --standalone --nproc_per_node=NUM_GPUS finetune/train_tokenizer.py

# 3. Fine-tune predictor (multi-GPU)
torchrun --standalone --nproc_per_node=NUM_GPUS finetune/train_predictor.py

# 4. Backtest
python finetune/qlib_test.py --device cuda:0
```

Configuration: `finetune/config.py` — controls data paths, time ranges, hyperparameters (lr, batch size, epochs), and backtesting parameters.

### CSV Pipeline (`finetune_csv/`)

For custom CSV data. Supports YAML configuration and single-GPU training.

```bash
python finetune_csv/train_sequential.py --config configs/your_config.yaml
```

## Web UI

**File:** `webui/app.py` — Flask application on port 7070

| Endpoint | Method | Purpose |
|---|---|---|
| `/` | GET | Web interface |
| `/api/available_models` | GET | List model variants |
| `/api/load_model` | POST | Load model from Hub |
| `/api/data_files` | GET | List data files |
| `/api/load_data` | POST | Load and validate CSV/feather |
| `/api/predict` | POST | Run prediction |
| `/api/save_results` | POST | Export results |

```bash
cd webui && python run.py
```

## Testing

```bash
pytest tests/test_kronos_regression.py -v
```

Tests validate prediction output against known baselines at relative tolerance 1e-5. Parameterized over context lengths (512, 256) using Kronos-small with a fixed model revision and seed.

## Dependencies

**Core:** torch >= 2.0.0, pandas, numpy, huggingface_hub, safetensors, einops

**Optional:** qlib (fine-tuning), Flask + Flask-CORS + Plotly (web UI), matplotlib (visualization), comet_ml (experiment tracking)
