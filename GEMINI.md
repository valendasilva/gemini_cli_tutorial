# Project Sharp (P_OPEN Model)

This project focuses on building and documenting propensity models, specifically the "Push Open" (P_OPEN) model for predicting the probability that a user will open a push notification in Food and Groceries verticals.

## Project Overview

- **Core Goal:** Predict push notification open propensity to optimize CRM campaigns.
- **Main Technologies:**
  - **Python:** Language for analysis and automation.
  - **BigQuery:** Primary data warehouse and feature engineering engine (SQL-driven).
  - **Poetry:** Dependency management.
  - **Pandas & LightGBM:** For data manipulation and model training.
  - **DeepEval:** For LLM/model evaluation.
  - **Optuna:** For hyperparameter optimization.
  - **Sentence Transformers:** For text-based feature extraction.

## Directory Structure

- `dataset/`: Contains SQL scripts (`.sql`) for BigQuery feature engineering.
  - `dataset_p_open.sql`: Feature engineering for the Push Open model.
  - `dataset_p_conv.sql`: Feature engineering for the Conversion model.
- `docs/`: Automatically generated documentation files (JSON and TXT).
- `notebooks/`: Jupyter notebooks for Exploratory Data Analysis (EDA) and model experimentation.
- `.gemini/`: Custom Gemini configurations for project-specific automation.
  - `agents/`: Custom agents like `ml-feature-refactorer` for SQL improvements.
  - `skills/`: Custom skills like `sql-dataset-to-google-doc` for documentation automation.

## Building and Running

### Environment Setup
1. Ensure you have Python 3.10 and Poetry installed.
2. Install dependencies:
   ```bash
   poetry install
   ```

### Data Pipeline
- The datasets are generated directly in BigQuery using the SQL scripts in `dataset/`.
- To run a script, you can use the BigQuery console or a CLI tool like `bq`.

### Documentation Generation
A custom Gemini skill is available to generate Google Docs from SQL files:
1. Use the `sql-dataset-to-google-doc` skill.
2. It reads a SQL file, generates a JSON summary, renders a TXT file, and finally creates a Google Doc.

## Development Conventions

- **SQL Engineering:** Follow the established structure in `dataset/dataset_p_open.sql` (Temporary tables, clustering, sampling, feature blocks).
- **Sampling:** A 10% stratified sample is standard for development to manage BigQuery costs and processing time.
- **Documentation:** Always keep the local documentation in `docs/` updated using the automated skills.
- **Testing/Evaluation:** Use `deepeval` for model and pipeline evaluation where applicable.
