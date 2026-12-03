# VALID CASES
FROM --platform=linux/amd64 ubuntu:24.04 AS base
FROM nginx:1.25
FROM example/web-app:2.0
FROM ubuntu@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
FROM --platform=$BUILDPLATFORM golang:1.23 AS build

# Registry-qualified images are intentionally not Docker Hub links.
# INVALID / IGNORED CASE
FROM ghcr.io/example/other:latest
