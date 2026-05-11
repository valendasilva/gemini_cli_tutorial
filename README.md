# Project Sharp (P_OPEN Model)

This repository contains the feature engineering and workflow for the **P_OPEN (Push Open Propensity)** model. The primary goal is to predict the probability that a user will open a push notification for Food and Groceries verticals to optimize CRM campaigns.

## 🚀 Prerequisites

- **Python:** 3.10.x
- **Poetry:** Dependency manager.

## 🛠️ Environment Setup (venv)

This project uses [Poetry](https://python-poetry.org/) to manage virtual environments and dependencies deterministically.

1.  **Install dependencies:**
    Run the following command in the project root to create the virtual environment and install the required libraries:
    ```bash
    poetry install
    ```

2.  **Activate the virtual environment:**
    To work within the environment created by Poetry:
    ```bash
    poetry shell
    ```

3.  **Configure Jupyter Kernel (Optional):**
    If you plan to use the notebooks in `notebooks/`, ensure the kernel points to the poetry venv:
    ```bash
    poetry run python -m ipykernel install --user --name=sharp-venv
    ```

## 📁 Repository Structure

- `dataset/`: Contains BigQuery SQL scripts (`.sql`). This is where the heavy feature engineering logic resides.
  - `dataset_p_open.sql`: Main pipeline for the open propensity model.
  - `dataset_p_conv.sql`: Pipeline for the conversion propensity model.
- `notebooks/`: Jupyter notebooks for Exploratory Data Analysis (EDA) and model experimentation.
- `docs/`: Automatically generated technical documentation for the datasets.
- `.gemini/`: AI agents and custom skills configurations to automate refactoring and documentation.

## 📊 Data Pipeline

Data generation is performed directly in **BigQuery**. The scripts in `dataset/` are designed to be executed in the Google Cloud Console or via CLI tools like `bq`.

**Note:** By default, scripts use a **10% stratified sample** of active users to optimize costs during development.

## 🧪 Core Technologies

- **BigQuery:** Large-scale data processing.
- **DeepEval:** Pipeline and model quality evaluation.

---
**Owner:** Valentina Da Silva (valentina.dasilva@pediosya.com)
