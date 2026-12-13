import os
from datetime import date, datetime, timedelta
import pymysql
from flask import Flask, render_template, request, redirect, url_for, session, flash, jsonify
from werkzeug.security import generate_password_hash, check_password_hash

app = Flask(__name__)
app.secret_key = os.environ.get('SECRET_KEY', 'dev-secret-key')

def get_db_connection():
    use_ssl = os.environ.get('DB_SSL', 'true').lower() == 'true'
    ssl_config = {'ca': '/app/rds-ca-bundle.pem'} if use_ssl else None

    return pymysql.connect(
        host=os.environ.get('DB_HOST', 'db'),
        user=os.environ.get('DB_USER', 'hotel_user'),
        password=os.environ.get('DB_PASSWORD', 'hotel_pass'),
        database=os.environ.get('DB_NAME', 'hotel_db'),
        port=int(os.environ.get('DB_PORT', 3306)),
        ssl=ssl_config,
        # [DR 추가] RDS TLS 인증서/호스트 검증 및 DB 연결 시간 제한.
        ssl_verify_cert=use_ssl,
        ssl_verify_identity=use_ssl,
        connect_timeout=5, read_timeout=15, write_timeout=15,
        cursorclass=pymysql.cursors.DictCursor
    )

def get_available_stock(cursor, room_id, total_stock, check_in_date, check_out_date):
    """선택한 기간(check_in ~ check_out) 중 가장 예약이 많이 겹치는 날을 기준으로 잔여 객실 계산"""
    cursor.execute("""
        SELECT check_in, check_out FROM reservations
        WHERE room_id = %s AND check_in < %s AND check_out > %s
    """, (room_id, check_out_date, check_in_date))
    overlaps = cursor.fetchall()

    max_booked = 0
    curr = check_in_date
    while curr < check_out_date:
        booked = sum(1 for r in overlaps if r['check_in'] <= curr < r['check_out'])
        if booked > max_booked:
            max_booked = booked
        curr += timedelta(days=1)

    return max(0, total_stock - max_booked)

@app.route('/')
def index():
    # 기본 조회 기간: 오늘 ~ 내일 (1박)
    default_in = date.today()
    default_out = default_in + timedelta(days=1)

    conn = get_db_connection()
    try:
        with conn.cursor() as cursor:
            cursor.execute("SELECT * FROM rooms")
            rooms = cursor.fetchall()
            for room in rooms:
                room['available'] = get_available_stock(
                    cursor, room['id'], room['stock'], default_in, default_out
                )

            my_reservations = []
            if 'user_id' in session:
                cursor.execute("""
                    SELECT r.id, rm.room_type, r.check_in, r.check_out, r.guests, r.created_at
                    FROM reservations r
                    JOIN rooms rm ON r.room_id = rm.id
                    WHERE r.user_id = %s
                    ORDER BY r.created_at DESC
                """, (session['user_id'],))
                my_reservations = cursor.fetchall()
    finally:
        conn.close()

    return render_template(
        'index.html',
        rooms=rooms,
        reservations=my_reservations,
        default_in=default_in.strftime('%Y-%m-%d'),
        default_out=default_out.strftime('%Y-%m-%d')
    )

@app.route('/api/availability')
def api_availability():
    """달력에서 기간을 선택할 때 실시간으로 잔여 객실 수를 반환하는 API"""
    check_in_str = request.args.get('check_in')
    check_out_str = request.args.get('check_out')
    try:
        check_in_date = datetime.strptime(check_in_str, '%Y-%m-%d').date()
        check_out_date = datetime.strptime(check_out_str, '%Y-%m-%d').date()
        if check_out_date <= check_in_date:
            return jsonify({'error': '체크아웃은 체크인 이후여야 합니다.'}), 400
    except (TypeError, ValueError):
        return jsonify({'error': '날짜 형식이 올바르지 않습니다.'}), 400

    conn = get_db_connection()
    try:
        with conn.cursor() as cursor:
            cursor.execute("SELECT * FROM rooms")
            rooms = cursor.fetchall()
            result = []
            for room in rooms:
                avail = get_available_stock(
                    cursor, room['id'], room['stock'], check_in_date, check_out_date
                )
                result.append({
                    'id': room['id'],
                    'room_type': room['room_type'],
                    'price': room['price'],
                    'available': avail
                })
    finally:
        conn.close()
    return jsonify(result)

@app.route('/register', methods=['POST'])
def register():
    username = request.form['username']
    password = generate_password_hash(request.form['password'])

    conn = get_db_connection()
    try:
        with conn.cursor() as cursor:
            cursor.execute("INSERT INTO users (username, password) VALUES (%s, %s)", (username, password))
        conn.commit()
        flash('회원가입이 완료되었습니다. 로그인해 주세요.')
    except pymysql.IntegrityError:
        flash('이미 존재하는 아이디입니다.')
    finally:
        conn.close()
    return redirect(url_for('index'))

@app.route('/login', methods=['POST'])
def login():
    username = request.form['username']
    password = request.form['password']

    conn = get_db_connection()
    try:
        with conn.cursor() as cursor:
            cursor.execute("SELECT * FROM users WHERE username = %s", (username,))
            user = cursor.fetchone()
            if user and check_password_hash(user['password'], password):
                session['user_id'] = user['id']
                session['username'] = user['username']
                flash(f"{username}님, 환영합니다.")
            else:
                flash('아이디 또는 비밀번호가 일치하지 않습니다.')
    finally:
        conn.close()
    return redirect(url_for('index'))

@app.route('/logout')
def logout():
    session.clear()
    flash('로그아웃되었습니다.')
    return redirect(url_for('index'))

@app.route('/reserve', methods=['POST'])
def reserve():
    if 'user_id' not in session:
        flash('예약하려면 먼저 로그인해야 합니다.')
        return redirect(url_for('index'))

    room_id = int(request.form['room_id'])
    check_in_str = request.form.get('check_in')
    check_out_str = request.form.get('check_out')
    guests = int(request.form.get('guests', 2))

    try:
        check_in_date = datetime.strptime(check_in_str, '%Y-%m-%d').date()
        check_out_date = datetime.strptime(check_out_str, '%Y-%m-%d').date()
        if check_out_date <= check_in_date:
            flash('체크아웃 날짜는 체크인 날짜보다 최소 1박 이후여야 합니다.')
            return redirect(url_for('index'))
    except (TypeError, ValueError):
        flash('숙박 기간을 올바르게 선택해 주세요.')
        return redirect(url_for('index'))

    conn = get_db_connection()
    try:
        with conn.cursor() as cursor:
            cursor.execute("SELECT stock FROM rooms WHERE id = %s FOR UPDATE", (room_id,))
            room = cursor.fetchone()
            if not room:
                flash('존재하지 않는 객실입니다.')
                return redirect(url_for('index'))

            available = get_available_stock(cursor, room_id, room['stock'], check_in_date, check_out_date)
            if available <= 0:
                flash('선택하신 기간에는 해당 객실이 매진되었습니다.')
                return redirect(url_for('index'))

            cursor.execute("""
                INSERT INTO reservations (user_id, room_id, check_in, check_out, guests)
                VALUES (%s, %s, %s, %s, %s)
            """, (session['user_id'], room_id, check_in_date, check_out_date, guests))
        conn.commit()
        flash(f'예약이 완료되었습니다! ({check_in_str} ~ {check_out_str})')
    except Exception as e:
        conn.rollback()
        flash(f'예약 중 오류가 발생했습니다: {e}')
    finally:
        conn.close()
    return redirect(url_for('index'))

@app.route('/cancel/<int:reservation_id>', methods=['POST'])
def cancel_reservation(reservation_id):
    if 'user_id' not in session:
        flash('로그인이 필요합니다.')
        return redirect(url_for('index'))

    conn = get_db_connection()
    try:
        with conn.cursor() as cursor:
            affected = cursor.execute(
                "DELETE FROM reservations WHERE id = %s AND user_id = %s",
                (reservation_id, session['user_id'])
            )
        conn.commit()
        if affected > 0:
            flash(f'예약번호 #{reservation_id}이(가) 취소되었습니다.')
        else:
            flash('취소할 수 없는 예약입니다.')
    except Exception as e:
        conn.rollback()
        flash(f'예약 취소 중 오류가 발생했습니다: {e}')
    finally:
        conn.close()
    return redirect(url_for('index'))

if __name__ == '__main__':
    # [DR 추가] 웹 서버 디버그 모드 비활성화 (운영 WSGI 서버는 별도 개선 필요).
    app.run(host='0.0.0.0', port=5000, debug=False)
