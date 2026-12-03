FROM --platform=linux/amd64 ubuntu:24.04 AS base
FROM nginx:1.25
FROM example/web-app:2.0

# Registry-qualified images are intentionally not Docker Hub links.
FROM ghcr.io/example/other:latest
