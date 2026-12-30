// Books seats at a fixed rate, however slow the answers are, and prints one line per request.
// Users A and B ask for the same new seat at the same moment. User C asks for it LATE seconds later.
// Needs HOST (or URL) and SECONDS, how long A and B book. Seat numbers start at 1 and equal the seat ids.
// Line: user, seat, start (ms since 1970), HTTP status, seconds, booking id, k6 error code, "app" if LastSeat wrote the answer.
// Status 000 means no answer. Status OLD means it was not sent, because the login was too old.
import http from 'k6/http';
import exec from 'k6/execution';

const RATE = 2; // seats per second
const TIMEOUT = Number(__ENV.TIMEOUT || 45); // seconds, longer than LastSeat waits for a free database connection
const LATE = Number(__ENV.LATE || 120);
const MAX_LOGIN_AGE = Number(__ENV.MAX_LOGIN_AGE || 14 * 60) * 1000; // LastSeat ends a login after 15 minutes
const URL = __ENV.URL || `https://${__ENV.HOST}`;
const SEATS = RATE * Number(__ENV.SECONDS);

export const options = {
  noConnectionReuse: true,
  dns: { policy: 'onlyIPv4' },
  scenarios: {
    seats: {
      executor: 'constant-arrival-rate',
      rate: RATE,
      timeUnit: '1s',
      duration: `${Number(__ENV.SECONDS) + LATE + 1}s`, // C's last seat comes LATE seconds after A and B are done
      preAllocatedVUs: RATE * TIMEOUT + 10, // enough when every request hangs until the timeout
      gracefulStop: `${TIMEOUT + 5}s`,
    },
  },
};

export function setup() {
  const headers = { 'Content-Type': 'application/json' };
  return ['A', 'B', 'C'].map((name) => {
    const login = JSON.stringify({ email: `${name}@example.com`, password: `${Math.random()}${Math.random()}` });
    http.post(`${URL}/auth/register`, login, { headers });
    const loginAt = Date.now(); // before the login, so the real age is never higher
    const answer = http.post(`${URL}/auth/login`, login, { headers });
    if (answer.status !== 200) exec.test.abort(`login of ${name} gave ${answer.status}`);
    return { name, loginAt, token: answer.json('access_token') };
  });
}

async function book(user, seat) {
  const start = Date.now();
  if (start - user.loginAt > MAX_LOGIN_AGE) {
    console.log([user.name, seat, start, 'OLD', 0, '-', 0, '-'].join('\t'));
    return;
  }
  const answer = await http.asyncRequest('POST', `${URL}/bookings`, JSON.stringify({ seat_id: seat }), {
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${user.token}` },
    timeout: `${TIMEOUT}s`,
  });
  const seconds = (Date.now() - start) / 1000;
  const body = answer.body || '';
  const status = answer.status === 0 ? '000' : answer.status;
  const id = answer.status === 201 ? (/"id":(\d+)/.exec(body) || [])[1] || '-' : '-';
  const app = answer.status === 201 || body.startsWith('{"detail"') ? 'app' : '-';
  console.log([user.name, seat, start, status, seconds, id, answer.error_code, app].join('\t'));
}

export default async function ([a, b, c]) {
  const seat = exec.scenario.iterationInTest + 1;
  const requests = [];
  if (seat <= SEATS) requests.push(book(a, seat), book(b, seat));
  if (seat > RATE * LATE && seat <= SEATS + RATE * LATE) requests.push(book(c, seat - RATE * LATE));
  await Promise.all(requests);
}
