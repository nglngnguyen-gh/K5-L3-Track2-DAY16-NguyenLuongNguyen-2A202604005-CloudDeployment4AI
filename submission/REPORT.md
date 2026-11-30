# Báo cáo Day 16 · Triển khai chatbot trên cloud

## Lượt chạy

| Trường | Giá trị |
| --- | --- |
| Cloud và cách triển khai | Google Cloud · CLI (`./gcp/lab.sh deploy v1`) · Artifact Registry + Cloud Run + Cloud Logging |
| Tên lab và Region | `day16-nguyenluongnguyen` · `us-central1` |
| Release, provider và model | `v1` · `gemini` · `gemini-3.1-flash-lite` |
| Image digest | `sha256:1b0170066f3adb19ce57355aaf582e65f508f20afd90392915f1c5f0e301971c` |

Project: project Google Cloud cá nhân, tự tạo riêng cho lab, có bật billing. Project ID được ẩn trong báo cáo.

## Deploy và kiểm chứng API

Dòng xác nhận deploy:

```text
Deployed v1 (sha256:1b0170066f3adb19ce57355aaf582e65f508f20afd90392915f1c5f0e301971c).
```

Dịch vụ chạy trên Cloud Run. Output của gcloud khi deploy:

```text
Service [day16-nguyenluongnguyen] revision [day16-nguyenluongnguyen-00002-hxk] has been deployed and is serving 100 percent of traffic.
Service URL: https://day16-nguyenluongnguyen-<project-number>.us-central1.run.app
```

Kết quả `./gcp/lab.sh verify`. Lệnh này gọi `/ready`, `/version` và `/chat` bằng ID token:

```text
DAY16_SMOKE {"status": "ok", "version": "v1", "model": "gemini-3.1-flash-lite", "provider": "gemini", "request_id": "8ad9c27fc04c493ba81d93b95c67db00", "reply": "Theo ghi chú Day 16, các bước chính để triển khai chatbot trên AWS bao gồm:\n\n1.  **Lưu trữ hình ảnh (ECR):** Đẩy (push) Docker image của chatbot lên Amazon Elastic Container Registry.\n2.  **Lên lịch dịch vụ (ECS):** Cấu hình Amazon ECS để quản lý việc chạy các container.\n3.  **Cung cấp tài nguyên (Fargate):** Sử dụng AWS Fargate làm môi trường tính toán (serverless) để chạy container mà không cần quản lý máy chủ.\n4.  **Giám sát (CloudWatch):** Thiết lập Amazon CloudWatch để thu thập và theo dõi nhật ký (logs) của chatbot."}
```

- Health (`/ready`): `status: ok`
- Release, provider và model đúng cấu hình: `v1` / `gemini` / `gemini-3.1-flash-lite`
- `/chat` trả về câu trả lời thật từ Gemini
- `request_id` trong response: `8ad9c27fc04c493ba81d93b95c67db00`

## Đối chiếu log

Kết quả `./gcp/lab.sh logs` (Cloud Logging của Cloud Run service):

```text
2026-11-30 10:42:57 INFO:     chat_ok request_id=8ad9c27fc04c493ba81d93b95c67db00 version=v1 latency_ms=1646 tool_calls=1
```

| Trường | Response (`DAY16_SMOKE`) | Log (`chat_ok`) | Kết quả |
| --- | --- | --- | --- |
| `request_id` | `8ad9c27fc04c493ba81d93b95c67db00` | `8ad9c27fc04c493ba81d93b95c67db00` | Khớp |
| Release | `v1` | `version=v1` | Khớp |
| `tool_calls` | — | `1` | Agent gọi tool `lookup_lab_topic` một lần |
| `latency_ms` | — | `1646` | ~1,6 giây |

## Danh tính, đường request và secret

**Danh tính deploy.** Đây là tài khoản Google cá nhân, đăng nhập bằng `gcloud auth login` và có vai trò Owner trên project. Tài khoản này bật API, tạo Artifact Registry repo, build và push image, tạo service account và secret, rồi chạy `gcloud run deploy`.

**Danh tính runtime.** Đây là một service account riêng do script tạo: `day16-nguyenluongnguyen@<project>.iam.gserviceaccount.com`. Container trên Cloud Run chạy dưới danh tính này (`--service-account`). Nó chỉ có đúng một quyền là `roles/secretmanager.secretAccessor`, và quyền này chỉ áp dụng trên secret của lab. Nó không có quyền deploy hay quản trị project. Như vậy danh tính deploy và danh tính runtime được tách riêng.

**Đường request.**
1. Máy cá nhân chạy `verify` và lấy ID token từ phiên gcloud (`gcloud auth print-identity-token`).
2. Request HTTPS được gửi tới URL `https://day16-nguyenluongnguyen-...run.app` kèm header `Authorization: Bearer <ID token>`.
3. Cloud Run kiểm tra IAM. Service được deploy với `--no-allow-unauthenticated --invoker-iam-check`, nên caller phải có quyền `run.routes.invoke`. Tài khoản Owner có sẵn quyền này.
4. Cloud Run chuyển request tới container ở cổng 8080, vào endpoint `/chat` của FastAPI.
5. App gọi Gemini API, agent gọi tool `lookup_lab_topic`, rồi trả về response kèm `request_id`.
6. App ghi dòng `chat_ok` ra stdout, và Cloud Logging tự thu log này theo revision.

**Cách runtime nhận key.** Key Gemini nằm trong `.env` trên máy cá nhân. Khi deploy, script đọc key và đưa vào Secret Manager dưới dạng một version mới của secret `day16-nguyenluongnguyen-llm-api-key`. Cloud Run revision được cấu hình `--set-secrets LLM_API_KEY=<secret>:<version>`. Khi container khởi động, Cloud Run dùng quyền của service account runtime để đọc secret và đưa nó vào biến môi trường `LLM_API_KEY`. Key không nằm trong image, không nằm trong repo, và không hiện trong cấu hình revision dưới dạng giá trị thô.

## Dọn tài nguyên

Lệnh dọn, chạy cùng checkout, cùng project, Region và `LAB_NAME` như lúc deploy:

```bash
./gcp/lab.sh destroy
```

Output:

```text
Delete request issued for: [day16-nguyenluongnguyen]
...done.
Deleted repository [day16-nguyenluongnguyen].
cleanup_ok lab=day16-nguyenluongnguyen
```

Sau khi dọn, đã kiểm tra lại và không còn tài nguyên của lab:

| Tài nguyên | Lệnh kiểm tra | Kết quả |
| --- | --- | --- |
| Cloud Run service | `gcloud run services list --region us-central1` | Rỗng |
| Artifact Registry repo | `gcloud artifacts repositories list --location us-central1` | Rỗng |
| Secret Manager secret | `gcloud secrets list` | Rỗng |
| Service account runtime | `gcloud iam service-accounts list --filter="email~^day16-nguyenluongnguyen@"` | Rỗng |

## Phần tự chọn hoặc lỗi còn gặp

### L4 · Phát hành và quay lui `v1 → v2 → v1`

| Bước | Revision Cloud Run | Image digest | `version` khi verify | `request_id` |
| --- | --- | --- | --- | --- |
| Deploy `v1` | `day16-nguyenluongnguyen-00002-hxk` | `sha256:1b0170…971c` | `v1` | `8ad9c27fc04c493ba81d93b95c67db00` |
| Deploy `v2` | `day16-nguyenluongnguyen-00003-dwr` | `sha256:1b0170…971c` | `v2` | `1c3cca9673cc47938df92a96dd81e114` |
| Quay lại `v1` | `day16-nguyenluongnguyen-00004-fk7` | `sha256:1b0170…971c` | `v1` | `24158ee7f28e4b55b022fdda74f5fab8` |

```text
Deployed v2 (sha256:1b0170066f3adb19ce57355aaf582e65f508f20afd90392915f1c5f0e301971c).
DAY16_SMOKE {"status": "ok", "version": "v2", "model": "gemini-3.1-flash-lite", "provider": "gemini", "request_id": "1c3cca9673cc47938df92a96dd81e114", ...}
Deployed v1 (sha256:1b0170066f3adb19ce57355aaf582e65f508f20afd90392915f1c5f0e301971c).
DAY16_SMOKE {"status": "ok", "version": "v1", "model": "gemini-3.1-flash-lite", "provider": "gemini", "request_id": "24158ee7f28e4b55b022fdda74f5fab8", ...}
```

Nhận xét: `v2` và `v1` có cùng digest vì mã nguồn không đổi, nên Docker build ra image giống hệt nhau. Khác biệt giữa hai release là revision Cloud Run mới (`00003`, rồi `00004`) và biến `APP_VERSION`, cũng là thứ quyết định trường `version` trong response. Mỗi lần deploy, script thêm một version mới cho secret; lần quay lại `v1` dùng secret version 4. Tham số `--immutable-tags` của repo không cho ghi đè tag cũ, nên muốn image khác thì phải dùng tag mới.

### Lỗi đã gặp và cách xử lý

1. **Startup probe thất bại khi deploy lần đầu.**
   - Thông báo: `ERROR: (gcloud.run.deploy) The user-provided container failed the configured startup probe checks.`
   - Log revision cho thấy app khởi động bình thường (`agent_ready version=v1 provider=gemini ...`), nhưng probe gọi sai đường dẫn: `STARTUP HTTP probe failed 6 times ... path "C:/Program Files/Git/ready"`.
   - Nguyên nhân: Git Bash (MSYS) trên Windows tự đổi tham số `httpGet.path=/ready` thành đường dẫn Windows khi gọi `gcloud`. Biến môi trường `DAY16_HEALTH_PATH=/ready` mà `verify` dùng cũng bị đổi theo cách này.
   - Xử lý: đặt `MSYS2_ARG_CONV_EXCL="httpGet"` và `MSYS2_ENV_CONV_EXCL="DAY16_HEALTH_PATH"` trước khi chạy script. Không dùng `MSYS_NO_PATHCONV=1`, vì nó làm hỏng các đường dẫn khác mà script truyền cho Docker và Python.

2. **`Artifact Registry repository day16-nguyenluongnguyen belongs to another lab run` khi deploy lại.**
   - Đã kiểm tra: owner token trong `gcp/.states/cli/...` khớp với nhãn `day16_owner` trên repo, Cloud Run service, service account và secret. Tài nguyên đúng là của lượt chạy này.
   - Nguyên nhân: hàm `resource_state` trong `gcp/lab.sh` gộp stderr vào kết quả (`2>&1`). Lệnh `gcloud artifacts repositories describe` in thêm `Encryption: ...` và `Repository Size: ...`, nên chuỗi so sánh không khớp.
   - Xử lý: sửa `gcp/lab.sh` để chỉ so sánh dòng cuối của output và bỏ ký tự `\r`. Phép kiểm tra quyền sở hữu vẫn giữ nguyên. Sau khi sửa, `deploy` và `destroy` đều chạy thành công.
