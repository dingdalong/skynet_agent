SHELL := /bin/sh
.DEFAULT_GOAL := help

export BASE_IMAGE_MODE BASE_IMAGE_REGISTRY BASE_IMAGE_TAG BASE_IMAGE_PULL_ALWAYS \
	ENV_IMAGE_MODE ENV_IMAGE_REGISTRY ENV_IMAGE_TAG ENV_IMAGE_PULL_ALWAYS \
	OFFLINE BUILD_NETWORK BUILD_PLATFORM EXPORT_PLATFORM

ENV_IMAGE_ENV := BASE_IMAGE_MODE="$(BASE_IMAGE_MODE)" BASE_IMAGE_REGISTRY="$(BASE_IMAGE_REGISTRY)" BASE_IMAGE_TAG="$(BASE_IMAGE_TAG)" BASE_IMAGE_PULL_ALWAYS="$(BASE_IMAGE_PULL_ALWAYS)" \
	ENV_IMAGE_MODE="$(ENV_IMAGE_MODE)" ENV_IMAGE_REGISTRY="$(ENV_IMAGE_REGISTRY)" ENV_IMAGE_TAG="$(ENV_IMAGE_TAG)" ENV_IMAGE_PULL_ALWAYS="$(ENV_IMAGE_PULL_ALWAYS)" \
	OFFLINE="$(OFFLINE)" BUILD_PLATFORM="$(BUILD_PLATFORM)"
ENV_IMAGES := $(ENV_IMAGE_ENV) sh env-images.sh

.NOTPARALLEL:
.PHONY: help images platform-build platform-runtime platform-dev k8s-tools agent-workspace-base agent-browser-base

help:
	@printf '%s\n' \
		"  make images                准备全部 6 个第 2 层领域环境镜像" \
		"  make platform-build        准备带 libarchive-dev 的平台编译环境镜像" \
		"  make platform-runtime      准备带 libarchive13t64 的平台运行环境镜像" \
		"  make platform-dev          准备带 libarchive-dev 与 Node 的平台开发环境镜像" \
		"  make k8s-tools             准备校验版 kubectl + crane 工具镜像" \
		"  make agent-workspace-base  准备 Agent 工作区沙盒基础系统镜像" \
		"  make agent-browser-base    准备 Agent 浏览器沙盒基础镜像（Playwright + Chromium）"

images:
	@$(ENV_IMAGES) ensure

platform-build:
	@$(ENV_IMAGES) ensure platform-build

platform-runtime:
	@$(ENV_IMAGES) ensure platform-runtime

platform-dev:
	@$(ENV_IMAGES) ensure platform-dev

k8s-tools:
	@$(ENV_IMAGES) ensure k8s-tools

agent-workspace-base:
	@$(ENV_IMAGES) ensure agent-workspace-base

agent-browser-base:
	@$(ENV_IMAGES) ensure agent-browser-base
