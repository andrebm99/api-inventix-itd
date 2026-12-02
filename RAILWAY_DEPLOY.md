# Despliegue de InventiX en Railway con Docker

La arquitectura recomendada usa tres servicios dentro del mismo proyecto de Railway:

1. `MySQL`: base administrada por Railway.
2. `Backend`: este repositorio NestJS, construido con su `Dockerfile`.
3. `Frontend`: repositorio React/Vite, construido con su `Dockerfile` y servido por Nginx.

## 1. Crear los servicios

1. Crea un proyecto vacío en Railway.
2. Agrega una base MySQL.
3. Agrega un servicio `Backend` y conecta el repositorio `api-inventix-itd`.
4. Agrega un servicio `Frontend` y conecta el repositorio `frontend-inventix-itd`.
5. Genera un dominio público para Backend y otro para Frontend.

Railway detectará automáticamente el archivo `Dockerfile` situado en la raíz de cada repositorio.

## 2. Variables del Backend

Configura estas variables en el servicio `Backend`:

```env
NODE_ENV=production
DATABASE_URL=${{MySQL.MYSQL_URL}}
CORS_ORIGIN=https://${{Frontend.RAILWAY_PUBLIC_DOMAIN}}
JWT_SECRET=PEGA_AQUI_UN_SECRETO_ALEATORIO_DE_32_O_MAS_CARACTERES
JWT_EXPIRES_IN=1d
JWT_ISSUER=inventix-api
JWT_AUDIENCE=inventix-frontend
GEMINI_API_KEY=PEGA_AQUI_TU_CLAVE_REAL
GEMINI_MODEL=gemini-3.5-flash-lite
GEMINI_TIMEOUT_MS=15000
```

No es necesario definir `PORT`: Railway lo inyecta y NestJS ya escucha en `0.0.0.0`.

Genera el JWT secret localmente sin publicarlo:

```bash
npm run auth:secret
```

En `Backend > Settings > Deploy` configura:

- Pre-deploy command: `npm run db:setup`
- Pre-deploy timeout: `300`
- Healthcheck path: `/`
- Restart policy: `On Failure`

El pre-deploy crea/actualiza el esquema Prisma, instala los 20 procedimientos almacenados y verifica la base. Si algo falla, Railway no activa el despliegue.

## 3. Variables del Frontend

Configura en el servicio `Frontend`:

```env
VITE_API_URL=https://${{Backend.RAILWAY_PUBLIC_DOMAIN}}/api/v1
```

Esta variable se incorpora durante la compilación de Vite. Si la cambias, debes volver a desplegar el frontend.

En `Frontend > Settings > Deploy` configura:

- Healthcheck path: `/health`
- Restart policy: `On Failure`

Railway inyecta `PORT`; la plantilla de Nginx escucha automáticamente en ese puerto.

## 4. Orden del primer despliegue

1. Despliega MySQL y espera a que esté activo.
2. Despliega Backend y verifica `https://DOMINIO-BACKEND/docs`.
3. Despliega Frontend.
4. Abre el dominio del frontend y registra la primera cuenta.

Los usuarios demo locales no se crean automáticamente en una base nueva. Para producción es preferible registrar la primera empresa desde el formulario del sistema.

## 5. Comprobaciones posteriores

- `GET https://DOMINIO-BACKEND/` responde `200`.
- Swagger abre en `https://DOMINIO-BACKEND/docs`.
- El frontend abre en su dominio y permite iniciar sesión/registrarse.
- Las peticiones del navegador van al dominio del Backend y no a `localhost`.
- En los logs del pre-deploy aparecen 20 procedimientos instalados y verificados.
- `GET /api/v1/ia/proveedor` informa `provider: gemini`.

No publiques `.env`, `DATABASE_URL`, `JWT_SECRET` ni `GEMINI_API_KEY` en GitHub.
