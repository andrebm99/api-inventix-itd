import 'dotenv/config';
import { JwtService } from '@nestjs/jwt';

const secret = process.env.JWT_SECRET?.trim();
const issuer = process.env.JWT_ISSUER?.trim() || 'inventix-api';
const audience = process.env.JWT_AUDIENCE?.trim() || 'inventix-frontend';
const expiresIn = process.env.JWT_EXPIRES_IN?.trim() || '1d';

if (!secret || secret.length < 32) {
  throw new Error('JWT_SECRET no está configurado de forma segura');
}

const jwt = new JwtService({
  secret,
  signOptions: { algorithm: 'HS256', issuer, audience, expiresIn },
  verifyOptions: { algorithms: ['HS256'], issuer, audience },
});
const token = await jwt.signAsync({
  sub: 'jwt-self-check',
  correo: 'check@inventix.local',
});
const payload = await jwt.verifyAsync(token);

if (payload.sub !== 'jwt-self-check' || !payload.iat || !payload.exp) {
  throw new Error('El JWT generado no contiene los claims esperados');
}

console.log('✓ JWT firmado y verificado correctamente');
console.log(`✓ Emisor: ${issuer}`);
console.log(`✓ Audiencia: ${audience}`);
console.log(`✓ Expiración configurada: ${expiresIn}`);
