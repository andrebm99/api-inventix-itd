import { JwtService } from '@nestjs/jwt';
import { describe, expect, it } from 'vitest';

const secret = 'unit-test-secret-with-more-than-32-characters';
const issuer = 'inventix-api';
const audience = 'inventix-frontend';

function createJwtService() {
  return new JwtService({
    secret,
    signOptions: { algorithm: 'HS256', issuer, audience, expiresIn: '1h' },
    verifyOptions: { algorithms: ['HS256'], issuer, audience },
  });
}

describe('JWT configuration', () => {
  it('signs and verifies the expected identity and standard claims', async () => {
    const jwt = createJwtService();
    const token = await jwt.signAsync(
      { sub: 'user-1', correo: 'ana@example.com', nombre: 'Ana' },
      { jwtid: 'token-id-1' },
    );
    const payload = await jwt.verifyAsync(token);

    expect(payload).toMatchObject({
      sub: 'user-1',
      correo: 'ana@example.com',
      nombre: 'Ana',
      iss: issuer,
      aud: audience,
      jti: 'token-id-1',
    });
    expect(payload.exp).toBeGreaterThan(payload.iat);
  });

  it('rejects a token signed with another secret', async () => {
    const validVerifier = createJwtService();
    const attacker = new JwtService({
      secret: 'another-secret-with-more-than-32-characters',
    });
    const token = await attacker.signAsync({ sub: 'user-1' });

    await expect(validVerifier.verifyAsync(token)).rejects.toThrow();
  });

  it('rejects the wrong audience and expired tokens', async () => {
    const jwt = createJwtService();
    const wrongAudience = await jwt.signAsync(
      { sub: 'user-1' },
      { audience: 'another-client' },
    );
    const expired = await jwt.signAsync({ sub: 'user-1' }, { expiresIn: -1 });

    await expect(jwt.verifyAsync(wrongAudience)).rejects.toThrow();
    await expect(jwt.verifyAsync(expired)).rejects.toThrow();
  });
});
