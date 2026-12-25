package smstext

import (
	"testing"
	"unicode"
)

// TestCode lists messages as they really look. An empty want means that there is
// no one-time code, or that it is not clear which of the numbers it is.
func TestCode(t *testing.T) {
	t.Parallel()
	for language, messages := range map[string][]struct{ text, want string }{
		"简体中文": {
			{"【招商银行】验证码 482913，5 分钟内有效，请勿告诉他人。", "482913"},
			{"【知乎】您的验证码为：4829，10分钟内有效。", "4829"},
			{"【微信支付】验证码为482913,10分钟内有效,用于商户平台安全验证。", "482913"},
			{"【腾讯科技】482913（登录验证码），请在 5 分钟内填写。", "482913"},
			{"【快手】482913 短信登录验证码，5分钟内有效，请勿泄露。", "482913"},
			{"【哔哩哔哩】482913短信登录验证码，5分钟内有效，请勿泄露。", "482913"},
			{"482913 是您的 Facebook 验证码", "482913"},
			{"使用 482913 作为 Microsoft 帐户安全代码", "482913"},
			{"您的 Apple ID 代码为：482913。请勿与他人共享。", "482913"},
			{"您的动态密码为 839201，序号 12。", "839201"},
			{"【中国银行】您尾号8492的卡消费1200.00元，验证码482913，序号 1024。", "482913"},
			{"您正在向尾号 8492 的账户转账 5000 元，短信动态码：839201，请勿泄露。", "839201"},
			{"您尾号 8492 的卡支付 1200 元的验证码是 482913。", "482913"},
			{"【12306】验证码：482913，12306用户注册或既有用户手机核验专用，如非本人使用，敬请忽略。", "482913"},
			{"您于12月20日14:33登录手机银行，校验码 482913，2分钟内有效，客服95588。", "482913"},
			{"您的验证码如下：\n482913\n请在 5 分钟内输入。", "482913"},
			{"确认码 A7K9Q2，15 分钟内有效。", "A7K9Q2"},
			{"G-482913 是您的 Google 验证码。", "482913"},
			{"您的 WhatsApp 验证码：123-456\n也可以点此链接验证：v.whatsapp.com/123456", "123456"},
			{"验证码：482913。您正在使用短信验证码登录功能，该验证码仅用于身份验证，请勿泄露给他人使用。", "482913"},
			{"【某某公寓】您的开门密码为 482913，有效期至12月26日12:00。", "482913"},
			{"验证码是4829", "4829"},

			{"【菜鸟驿站】您的包裹已到幸福小区店，取件码 8-2-1024，请于今日 21:00 前领取。", "8-2-1024"},
			{"【菜鸟驿站】请凭3-2-5013到幸福小区南门店取件，地址：8号楼1层102室。", "3-2-5013"},
			{"请凭 12-4-5829 到幸福小区驿站取件，营业时间 8:00-21:00。", "12-4-5829"},
			{"【京东快递】取件码A12-304，东门自提点，营业时间 9:00-21:00。", "A12-304"},
			{"取件码：A-3-2019，请在 24 小时内取走。", "A-3-2019"},
			{"【丰巢】凭取件码『482913』至南门快递柜取件，24小时内免费。", "482913"},
			{"您的快件已放入智能柜，提货码：1024，单号 YT1234567890123。", "1024"},
			{"【某咖啡】您的取餐码 B1024，请到柜台领取。", "B1024"},

			{"【招商银行】您尾号 8821 的储蓄卡于 12 月 20 日 14:33 支出人民币 268.00 元，余额 10,233.50 元。", ""},
			{"【工商银行】如有疑问请致电95588。请勿泄露卡号、密码、验证码。", ""},
			{"【工商银行】请勿向任何人泄露短信验证码，客服热线：95588", ""},
			{"切勿将验证码告诉他人，客服电话是 95588。", ""},
			{"请勿将验证码告诉他人 客服:95588", ""},
			{"工行 95588 为您服务 请勿泄露验证码", ""},
			{"95588（请勿泄露验证码）", ""},
			{"您的房间是 1204（门锁密码见短信）", ""},
			{"1204 房间门锁密码已更新", ""},
			{"【12306】验证码已发送，请注意查收。", ""},
			{"验证码已发送至尾号 1234 的手机，5 分钟内有效。", ""},
			{"验证码有效期为 1440 分钟", ""},
			{"验证码对应的订单号为 48291302", ""},
			{"取件码有效期至：2026-12-26", ""},
			{"您申请的验证码已失效，请于 1440 分钟后重试。", ""},
			{"【美团】使用优惠码 SAVE2026 立减20元，2026年1月31日前有效。", ""},
			{"【某某】凭邀请码 A7K9Q2 领取新人礼。", ""},
			{"全场满 2000 减 300，兑换码 VIP2026 到店使用。", ""},
			{"【顺丰】两件包裹取件码 3-1-1024、3-1-1025，请凭码领取。", ""},
			{"取件码：3-1-1024；取件码：3-1-1025", ""},
			{"验证码 482913 或 739201 均可使用", ""},
			{"【中通】您的快递 78912345678901 已签收，如有问题请联系 95311。", ""},
			{"您的订单号 20241226 已发货，运单号 YT1234567。", ""},
			{"您已预约 12月26日 14:30 牙科，就诊号 1024，请提前 15 分钟到院。", ""},
			{"您的套餐剩余流量 1024MB，话费余额 88.50 元。查询请回复 1024。", ""},
			{"系统错误码 5002，请稍后再试。", ""},
			{"您关注的股票（代码 600036）今日大涨。", ""},
			{"请寄到幸福路 8 号，邮编 100000。", ""},
			{"交易流水号 84920192，金额 500.00 元。", ""},
			{"参考号 482913，请保留备查。", ""},
			{"明天 1024 房间开会，9:30 开始。", ""},
		},
		"繁體中文": {
			{"【蝦皮購物】驗證碼：482913，請勿將驗證碼提供給他人。", "482913"},
			{"【某某銀行】您的一次性密碼(OTP)為 839201，交易金額 NT$1,200，5 分鐘內有效。", "839201"},
			{"482913 是您的 LINE 認證碼", "482913"},
			{"您的包裹已到門市，取貨碼 4829，請於 12/30 前領取。", "4829"},
			{"您的安全碼：123 456", "123456"},

			{"【某電商】折扣碼 HAPPY2026 現折 $100", ""},
			{"您的訂單編號 241226001 已出貨，預計 12/28 送達。", ""},
			{"【某某銀行】末四碼 8492 刷卡 NT$1,200，授權碼 482913。", ""},
			{"請勿將驗證碼告訴他人，客服專線 02-0000-0000。", ""},
		},
		"English": {
			{"Your Amazon verification code is 482913. Do not share it with anyone.", "482913"},
			{"482913 is your Instagram code. Don't share it.", "482913"},
			{"Use 482913 as Microsoft account security code", "482913"},
			{"Your OTP for txn of USD 150.00 on card XX4829 is 918273. Valid for 5 minutes.", "918273"},
			{"G-482913 is your Google verification code.", "482913"},
			{"FB-48291 is your Facebook confirmation code", "48291"},
			{"<#> Your WhatsApp code: 123-456\nDon't share this code with others\n4sgLq1p5sV6", "123456"},
			{"Login code: 48291. Do not give this code to anyone, even if they say they are from Telegram!\n\n" +
				"This code can be used to log in to your Telegram account.", "48291"},
			{"Your login code is 482 913", "482913"},
			{"DO NOT share this Sign In code. We will NEVER call you or text you for it. Code 482913. Reply HELP if you didn't request it.", "482913"},
			{"482913 is your verification code for Example.\n@example.com #482913", "482913"},
			{"Enter the number on our site.\n@example.com #739104", "739104"},
			{"Enter the number on our site.\n\n@example.com #739104 %shop.example\n", "739104"},
			{"Your access code is 7K9Q2, valid for one hour.", "7K9Q2"},
			{"Steam Guard code: 7K9Q2", "7K9Q2"},
			{"Your parcel is in the locker. Pickup code: 482913. Open until 22:00.", "482913"},
			{"Your one-time password is 48291302.", "48291302"},
			{"Example Bank: OTP 839201 for your payment of GBP 49.90 to Example Shop.", "839201"},
			{"Your Uber code is 1234. Never share this code. Reply STOP to 46322 to unsubscribe.", "1234"},
			{"Your code for order 12345 is 67890.", "67890"},
			{"Enter this code to sign in: 482913", "482913"},
			{"The door code is 5521.", "5521"},
			{"Booking 4829 Access code 5521 Room 1204", "5521"},
			{"[#][Shop] 482913 is your verification code fJpzQvK2eu1", "482913"},

			{"Use promo code SAVE2026 for 20% off", ""},
			{"Use code WELCOME10 at checkout for 10% off.", ""},
			{"Use code 2026 at checkout and get 20% off.", ""},
			{"Our address: 1 Example Street, zip code 94107", ""},
			{"Error code 5002: please try again.", ""},
			{"Stock code 600036 rose today", ""},
			{"TOP 1-PICKUP CODE", ""},
			{"Order code AB1234 has shipped.", ""},
			{"Our staff will never ask for your code. Hotline: 48291.", ""},
			{"Do not share your OTP with anyone, call 48291 for help.", ""},
			{"@alice #meeting at 3pm", ""},
			{"@support #12345 is resolved", ""},
			{"@example.com #help", ""},
			{"@example.com #12345\nPlease have a look at this ticket.", ""},
			{"Your verification code expires in 1440 minutes.", ""},
			{"Room 1204 (door code in the app)", ""},
			{"Your parcel number 48291302 is on its way", ""},
			{"A verification code was sent to: XX0134", ""},
			{"Codes: 1234, 5678, 9012", ""},
			{"Your confirmation code is QX7T2M. Flight EX1024 departs 26 Dec 2026 at 14:30.", ""},
			{"Your booking reference is QX7T2M, gate closes at 14:30.", ""},
			{"Your code was sent to the number ending in 0134.", ""},
			{"Your code was sent to +1 202-555-0134.", ""},
			{"Your order 482913 is protected by a code.", ""},
			{"Your ticket number is 482913.", ""},
			{"Sort code 12-34-56, account 12345678.", ""},
			{"Codes 482913 and 739201 were sent to you.", ""},
			{"Your table is booked for 26/12/2026 at 19:30, party of 4.", ""},
			{"Rent of 1200 is due on 2026-12-31, reference 482913.", ""},
		},
		"Tiếng Việt": {
			{"Mã xác thực của bạn là 482913. Có hiệu lực trong 5 phút.", "482913"},
			{"Ma xac thuc cua ban la 482913. Khong chia se ma nay voi bat ky ai.", "482913"},
			{"Momo: Ma xac nhan 482913, het han sau 10 phut.", "482913"},
			{"Shopee: Ma xac minh 739201", "739201"},
			{"Ma kich hoat: 192837", "192837"},
			{"Su dung ma 482913 de xac thuc tai khoan", "482913"},
			{"Nhập mã 482913 để đăng nhập, không chia sẻ mã này.", "482913"},
			{"Vietcombank: Ma OTP giao dich 500,000 VND la 839201. Hieu luc 5 phut.", "839201"},
			{"Ma OTP cho don hang 241226 la 839201", "839201"},
			{"OTP 839201 cho giao dich 1.500.000d den TK 19012345678, luc 14:33 26/12/2026.", "839201"},
			{"482913 là mã xác minh Facebook của bạn", "482913"},
			{"[Zalo] Mã xác thực tài khoản của bạn là 4829", "4829"},
			{"Quy khach vui long nhap ma nhan hang 4829 tai tu do.", "4829"},

			{"Ma giao dich 84920192, so tien 500.000 VND.", ""},
			{"Ma don hang 241226AB da duoc giao.", ""},
			{"Ma khuyen mai TET2026 giam 20%", ""},
			{"Nhap ma TET2026 de giam 50k.", ""},
			{"Nhap ma 2026 de nhan qua", ""},
			{"Ma buu chinh 700000", ""},
			{"Khong cung cap ma OTP cho bat ky ai. Hotline: 19000000", ""},
			{"Khong cung cap ma OTP cho bat ky ai, hotline: 19000000", ""},
			{"TK 0123456789 +5,000,000VND luc 14:33 26/12/2026. SD 12,345,678VND.", ""},
		},
		"Deutsch": {
			{"Ihre TAN für die Überweisung von 1.250,00 EUR lautet 482913.", "482913"},
			{"mTAN 482913 für die Zahlung von 49,90 EUR an Example GmbH", "482913"},
			{"Ihr Einmalpasswort lautet: 739104.", "739104"},
			{"DHL Packstation: Ihr Abholcode lautet 582910. Abholbar bis 30.12.2026.", "582910"},
			{"482913 ist Ihr Bestätigungscode.", "482913"},
			{"Dein WhatsApp-Code: 123-456", "123456"},
			{"Verwende 482913 als Sicherheitscode für dein Microsoft-Konto", "482913"},
			{"Ihr Code: 4829 (gültig 10 Minuten)", "4829"},

			{"Unsere neue Adresse: Musterweg 5, PLZ 10115 Berlin", ""},
			{"Mit dem Gutscheincode SOMMER26 sparen Sie 10 %.", ""},
			{"Mit dem Code 2026 sparen Sie 10 % auf alles.", ""},
			{"Referenzcode 849201, bitte bei Rückfragen angeben.", ""},
			{"Ihr Termin am 26.12.2026 um 14:30 Uhr, Zimmer 1204.", ""},
			{"Ihre Bestellnummer 482913 ist unterwegs, Sendungsnummer 00340434161094000000.", ""},
			{"Geben Sie Ihre TAN nie weiter. Hotline: 0800 0000000", ""},
		},
		"Français": {
			{"Votre code de sécurité 3D Secure pour un paiement de 49,90 EUR chez Amazon est 827491.", "827491"},
			{"Votre mot de passe à usage unique est 619283.", "619283"},
			{"Chronopost : code de retrait 482910, à présenter avant le 30/12/2026.", "482910"},
			{"482913 est votre code Instagram.", "482913"},
			{"Votre code d’accès temporaire est le 4829.", "4829"},
			{"Utilisez 482913 comme code de sécurité pour votre compte Microsoft", "482913"},
			{"Code de vérification : 482 913", "482913"},

			{"Code postal 75008", ""},
			{"Code promo HIVER2026 : -20 % jusqu'au 31/12.", ""},
			{"Votre commande n° 482913 est expédiée.", ""},
			{"Ne communiquez jamais vos codes. Service client : 3639.", ""},
		},
		"Español": {
			{"Tu código de verificación es 482913.", "482913"},
			{"Example Banco: Código 482913 para confirmar tu compra de 120,50 EUR.", "482913"},
			{"482913 es tu código de Instagram.", "482913"},
			{"Su clave dinámica es 839201, válida por 5 minutos.", "839201"},
			{"Usa 482913 como código de seguridad de tu cuenta Microsoft", "482913"},
			{"Correos: código de recogida 4829. Disponible hasta el 30/12.", "4829"},

			{"Código postal 28013, Madrid.", ""},
			{"Código promocional VERANO26: 15 % de descuento.", ""},
			{"Con el código 2026 tienes un 20 % de descuento.", ""},
			{"Tu pedido 482913 ha salido. Código de seguimiento PK1234567.", ""},
		},
		"Português": {
			{"Seu código de verificação é 482913. Não compartilhe.", "482913"},
			{"482913 é o seu código de confirmação.", "482913"},
			{"Banco Example: token 839201 para confirmar Pix de R$ 150,00.", "839201"},
			{"Use 482913 como código de segurança da conta Microsoft", "482913"},
			{"Sua senha de uso único: 739104", "739104"},
			{"Código de retirada: 4829", "4829"},

			{"Use o cupom NATAL2026 e ganhe R$ 20.", ""},
			{"Código de rastreio AB123456789BR.", ""},
			{"Código promocional 2026 com 10% de desconto.", ""},
			{"Boleto de R$ 1.200,00 vence em 26/12/2026. Código de barras 34191790010104351004791020150008291070026000", ""},
		},
		"日本語": {
			{"【Amazon】ワンタイムパスワード：394812 誰にも教えないでください。", "394812"},
			{"メルカリ：認証番号は 4829 です。", "4829"},
			{"ヤマト運輸：ロッカー受取パスワードは 829104", "829104"},
			{"482913はあなたのInstagramコードです。", "482913"},
			{"認証コード「482913」を入力してください。", "482913"},
			{"G-482913 が Google の確認コードです。", "482913"},
			{"482913 を認証コードとして入力してください。", "482913"},
			{"LINEの認証番号：482913 この番号を他人に教えないでください。", "482913"},
			{"認証番号：４８２９１３", "482913"},
			{"お荷物を宅配ボックスに入れました。暗証番号：4829", "4829"},

			{"ご注文番号 482913 の商品を発送しました。", ""},
			{"お問い合わせ番号 1234-5678-9012 でご確認ください。", ""},
			{"クーポンコード SALE2026 で500円引き", ""},
			{"認証コードの有効期限は 1440 分です", ""},
			{"証券コード 7203 の株価が上昇しました", ""},
			{"郵便番号 100-0001", ""},
			{"ご予約番号は 4829 です。12月26日18:30にお待ちしております。", ""},
			{"お支払い金額 12,800円、確認番号 482913", ""},
		},
	} {
		t.Run(language, func(t *testing.T) {
			t.Parallel()
			for _, message := range messages {
				if got := Code(message.text); got != message.want {
					t.Errorf("Code(%q) = %q, want %q", message.text, got, message.want)
				}
			}
		})
	}
}

func TestCodeAfterEveryCapitalLetter(t *testing.T) {
	t.Parallel()
	for letter := range rune(unicode.MaxRune) {
		if !unicode.IsUpper(letter) {
			continue
		}
		if got := Code(string(letter) + " code: 4829139"); got != "4829139" {
			t.Errorf("after %c (%U) the code is %q", letter, letter, got)
		}
	}
}
