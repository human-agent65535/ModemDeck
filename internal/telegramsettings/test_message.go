package telegramsettings

import (
	"context"
	"errors"
	"net/http"

	"github.com/human-agent65535/modemdeck/internal/telegram"
)

const testMessage = "ModemDeck 测试消息：收到这条，说明这个机器人能用了。"

// SendTestMessage sends a message with the saved token to the saved chat, also
// for a bot that is switched off.
func (s *Service) SendTestMessage(ctx context.Context, id string) error {
	config, err := s.RuntimeConfig(ctx, id)
	if err != nil {
		return err
	}
	if config.BotToken == "" {
		return operationError(CodeTokenInvalid, "bot_token", "No bot token is saved", nil)
	}
	if config.ChatID == 0 {
		return operationError(CodeChatNotFound, "chat_id", "No chat ID is saved", nil)
	}
	bot, err := s.newBot(config.BotToken)
	if err != nil {
		return operationError(CodeTokenInvalid, "bot_token", "The saved bot token is not valid", err)
	}
	_, err = bot.SendMessage(ctx, telegram.SendMessageRequest{ChatID: config.ChatID, Text: testMessage})
	if err == nil {
		return nil
	}
	var apiError *telegram.APIError
	if errors.As(err, &apiError) {
		switch apiError.Code {
		case http.StatusUnauthorized, http.StatusNotFound:
			return operationError(CodeTokenInvalid, "bot_token", "Telegram does not accept the saved bot token", err)
		case http.StatusForbidden:
			return operationError(CodeChatNotStarted, "chat_id", "The bot may not write to this chat until somebody starts it there", err)
		case http.StatusBadRequest:
			return operationError(CodeChatNotFound, "chat_id", "Telegram cannot find the saved chat", err)
		}
	}
	return operationError(CodeUnreachable, "", "Telegram cannot be reached", err)
}
