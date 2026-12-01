# Cloud — Demos

Código de los tutoriales de **Cloud**

← [Volver al índice del repo](../../README.md)

## Demos

| Demo | Descripción | Carpeta |
|------|-------------|---------|
| **credentials-rotation** | Rotación de credenciales: RDS PostgreSQL, Secrets Manager, External Secrets y Reloader en EKS | [`credentials-rotation/`](./credentials-rotation/) |

### credentials-rotation

- **Qué hace:** crea con OpenTofu una VPC, una instancia RDS PostgreSQL pequeña (`db.t4g.small`) cuya contraseña de administrador rota RDS desde Secrets Manager, y un clúster EKS (módulo `daveopssh/platform`) con External Secrets y Stakater Reloader. `demo.sh` genera un usuario de aplicación con contraseña aleatoria (guardada en PostgreSQL y en Secrets Manager), crea una base de datos de prueba y despliega una app que la consulta cada pocos segundos. `./demo.sh rotate` cambia la contraseña y la app se recupera sola.
- **Docs del demo:** [`credentials-rotation/README.md`](./credentials-rotation/README.md)
- **Entrar al demo:**

  ```bash
  cd src/cloud/credentials-rotation
  ./demo.sh up
  ```

