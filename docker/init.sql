CREATE DATABASE IF NOT EXISTS hotel_db;
USE hotel_db;

CREATE TABLE IF NOT EXISTS users (
    id INT AUTO_INCREMENT PRIMARY KEY,
    username VARCHAR(50) NOT NULL UNIQUE,
    password VARCHAR(255) NOT NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS rooms (
    id INT AUTO_INCREMENT PRIMARY KEY,
    -- [DR 추가] 객실 유형 중복 방지.
    room_type VARCHAR(50) NOT NULL UNIQUE,
    price INT NOT NULL,
    stock INT NOT NULL DEFAULT 0 -- 이제 '전체 보유 객실 수'로 사용
);

CREATE TABLE IF NOT EXISTS reservations (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    room_id INT NOT NULL,
    check_in DATE NOT NULL,
    check_out DATE NOT NULL,
    guests INT NOT NULL DEFAULT 2,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    FOREIGN KEY (user_id) REFERENCES users(id),
    FOREIGN KEY (room_id) REFERENCES rooms(id)
);

-- [DR 추가] 반복 초기화 시 동일 객실 유형 삽입 방지.
INSERT IGNORE INTO rooms (room_type, price, stock) VALUES
('Standard Room', 120000, 5),
('Deluxe Room', 180000, 3),
('Suite Room', 350000, 1);
